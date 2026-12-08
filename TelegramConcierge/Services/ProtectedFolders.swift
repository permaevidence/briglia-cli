import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The folders macOS guards with a privacy prompt: Documents, Desktop and
/// Downloads (Briglia's landing folder is ~/Documents/Briglia).
///
/// When macOS has no answer yet for the program a process belongs to, the
/// process's first touch of such a folder waits inside the kernel until the
/// user answers macOS's prompt. For a Briglia started in the background (by
/// the Mac app at login, say) that can be hours. So Briglia's own touches of
/// these folders never run on the main thread or wait without a bound: they
/// run on a thread of their own, and the caller waits at most `bound`
/// seconds for them. A touch that has not come back by then is reported as
/// "macOS is still asking" and finishes on its own thread whenever the
/// answer comes.
enum ProtectedFolders {
    /// Seconds a caller waits for a touch that macOS may be holding.
    static let bound: TimeInterval = 3

    enum Touch<Value: Sendable>: Sendable {
        case done(Value)
        /// Not back within the bound: macOS is probably asking the user.
        case waiting
    }

    private final class Box<Value: Sendable>: @unchecked Sendable {
        let lock = NSLock()
        var continuation: CheckedContinuation<Touch<Value>, Never>?
    }

    /// Runs `body` on a thread of its own and waits at most `bound` seconds
    /// for it. A body that comes back later has its result handed to `late`
    /// (to close what it opened); nobody waits for it.
    static func touch<Value: Sendable>(bound: TimeInterval = ProtectedFolders.bound,
                                       _ body: @escaping @Sendable () -> Value,
                                       late: (@Sendable (Value) -> Void)? = nil) async -> Touch<Value> {
        let box = Box<Value>()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Touch<Value>, Never>) in
            box.lock.lock()
            box.continuation = continuation
            box.lock.unlock()
            let thread = Thread {
                let value = body()
                box.lock.lock()
                let waiter = box.continuation
                box.continuation = nil
                box.lock.unlock()
                if let waiter { waiter.resume(returning: .done(value)) } else { late?(value) }
            }
            thread.name = "briglia.protected-folder"
            thread.start()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + bound) {
                box.lock.lock()
                let waiter = box.continuation
                box.continuation = nil
                box.lock.unlock()
                waiter?.resume(returning: .waiting)
            }
        }
    }

    enum Opened: Sendable, Equatable {
        /// The descriptor, owned by the caller.
        case opened(Int32)
        case failed(Int32)
        case waiting
    }

    /// `open(path, O_RDONLY)` away from the caller's thread, waiting at most
    /// `bound` seconds. A descriptor that arrives late is closed.
    static func openForReading(_ path: String, bound: TimeInterval = ProtectedFolders.bound) async -> Opened {
        let outcome = await touch(bound: bound, { () -> Int32 in
            testHold(path)
            let fd = open(path, O_RDONLY | O_CLOEXEC)
            return fd >= 0 ? fd : -errno
        }, late: { fd in if fd >= 0 { close(fd) } })
        switch outcome {
        case .waiting: return .waiting
        case .done(let fd): return fd >= 0 ? .opened(fd) : .failed(-fd)
        }
    }

    enum FolderCheck: Sendable, Equatable {
        case opens
        /// EPERM or EACCES: this process may not use the folder.
        case refused(Int32)
        case failed(Int32)
        case waiting
    }

    /// Whether the folder at `path` opens, checked away from the caller's
    /// thread with the bound. Read access stands for both read and write:
    /// macOS answers once per folder for both.
    static func checkFolder(_ path: String, bound: TimeInterval = ProtectedFolders.bound) async -> FolderCheck {
        let outcome = await touch(bound: bound, { () -> Int32 in
            testHold(path)
            let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if fd < 0 { return errno }
            close(fd)
            return 0
        })
        switch outcome {
        case .waiting: return .waiting
        case .done(0): return .opens
        case .done(let code) where code == EPERM || code == EACCES: return .refused(code)
        case .done(let code): return .failed(code)
        }
    }

    // MARK: - Development seams (inert in release builds)

    /// `BRIGLIA_TEST_FOLDER_HOLD` names a FIFO and `BRIGLIA_TEST_PROTECTED_ROOTS`
    /// lists folders (colon-separated, absolute). A touch of a path inside one
    /// of them first opens the FIFO for reading, which waits until a test
    /// opens it for writing: the way macOS holds a touch until the user
    /// answers. Every function that touches these folders calls this first.
    static func testHold(_ path: String) {
        guard adaCLIVersion.hasSuffix("-dev") else { return }
        let environment = ProcessInfo.processInfo.environment
        guard let fifo = environment["BRIGLIA_TEST_FOLDER_HOLD"], fifo.hasPrefix("/"),
              let roots = environment["BRIGLIA_TEST_PROTECTED_ROOTS"] else { return }
        let target = URL(fileURLWithPath: path).standardizedFileURL.path
        let inside = roots.split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }.contains { raw in
            let root = URL(fileURLWithPath: raw).standardizedFileURL.path
            return target == root || target.hasPrefix(root + "/")
        }
        guard inside else { return }
        let fd = open(fifo, O_RDONLY | O_CLOEXEC)
        if fd >= 0 { close(fd) }
    }

    /// `BRIGLIA_TEST_EXPORT_HOME`: the home folder /exportmind uses (its
    /// Desktop inside), so tests never write to the real ones.
    static func homeFolder() -> URL {
        if adaCLIVersion.hasSuffix("-dev"), let home = ProcessInfo.processInfo.environment["BRIGLIA_TEST_EXPORT_HOME"],
           home.hasPrefix("/") {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }
}

extension ProtectedFolders.Touch: Equatable where Value: Equatable {}
