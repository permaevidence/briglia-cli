import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Selftests that re-run themselves in a child (a private process name, a
/// scratch home) must never leave that child behind (toolchain M3: four
/// orphaned `briglia-mw-macapps-selftest --child` processes ran for ~18 h
/// after their parents died). The parent starts the child as the leader of a
/// new process group and forwards TERM/INT/HUP to that group; the child
/// watches its parent and, once the parent is gone (even after a SIGKILL,
/// which no handler sees), stops its own group.
enum SelftestChild {
    static let parentKey = "BRIGLIA_SELFTEST_PARENT_PID"

    nonisolated(unsafe) private static var childGroup: pid_t = 0
    nonisolated(unsafe) private static var sources: [DispatchSourceSignal] = []

    /// Runs `exe args` with stdio inherited, waits, and returns its exit
    /// status (128 + signal for a signal death). A TERM/INT/HUP sent to this
    /// process stops the child's group (TERM, then KILL after 3 s) and then
    /// this process exits with 128 + that signal.
    static func run(_ exe: String, _ args: [String], env: [String: String]) -> Int32 {
        var env = env
        env[parentKey] = "\(getpid())"
        #if os(Linux)
        var attr = posix_spawnattr_t()
        #else
        var attr: posix_spawnattr_t? = nil
        #endif
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        var defaultSigs = sigset_t(); sigemptyset(&defaultSigs)
        for s in [SIGTERM, SIGINT, SIGHUP, SIGPIPE] { sigaddset(&defaultSigs, s) }
        var emptyMask = sigset_t(); sigemptyset(&emptyMask)
        posix_spawnattr_setsigdefault(&attr, &defaultSigs)
        posix_spawnattr_setsigmask(&attr, &emptyMask)
        posix_spawnattr_setpgroup(&attr, 0)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP) | Int16(POSIX_SPAWN_SETSIGDEF) | Int16(POSIX_SPAWN_SETSIGMASK))
        let argv = ([exe] + args).map { strdup($0) } + [nil]
        let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for p in argv { free(p) }; for p in envp { free(p) } }
        // Signals are handled before the child exists, so none is lost.
        for s in [SIGTERM, SIGINT, SIGHUP] { forward(s) }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, exe, nil, &attr, argv, envp)
        guard rc == 0 else {
            FileHandle.standardError.write(Data("✖ could not start the selftest child \(exe): \(String(cString: strerror(rc)))\n".utf8))
            return 2
        }
        childGroup = pid
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        childGroup = 0
        // Anything the child left in its group goes with it.
        if killpg(pid, 0) == 0 { _ = killpg(pid, SIGKILL) }
        let term = status & 0x7f
        return term == 0 ? (status >> 8) & 0xff : 128 + term
    }

    private static func forward(_ sig: Int32) {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        src.setEventHandler {
            let g = childGroup
            if g > 0 {
                _ = killpg(g, SIGTERM)
                let end = Date().addingTimeInterval(3)
                while Date() < end && killpg(g, 0) == 0 { usleep(50_000) }
                if killpg(g, 0) == 0 { _ = killpg(g, SIGKILL) }
            }
            exit(128 + sig)
        }
        src.resume()
        sources.append(src)
    }

    /// In the child: when the environment names this process's parent, a
    /// watcher stops this process group once that parent is gone. The
    /// variable is removed at once, so no grandchild ever acts on it.
    static func watchParent() {
        guard let v = getenv(parentKey) else { return }
        let want = Int32(String(cString: v)) ?? -1
        unsetenv(parentKey)
        // Only the child `run` started: it leads its own group (a grandchild
        // never sees the variable: it is removed above, before anything starts).
        guard want > 1, getpgrp() == getpid() else { return }
        // The parent may have died before this ran (round 1, R3): that is the
        // same as dying later.
        guard getppid() == want else { stopOwnGroup(want) }
        // Round 2: this process may also end normally after its parent died
        // and before the watcher noticed; then its exit stops the group (a
        // live parent does that itself once it reaps this process).
        watchedParent = want
        atexit {
            if SelftestChild.watchedParent > 1, getppid() != SelftestChild.watchedParent { _ = killpg(getpgrp(), SIGKILL) }
        }
        let t = Thread {
            while getppid() == want { usleep(250_000) }
            stopOwnGroup(want)
        }
        t.stackSize = 1 << 16
        t.start()
    }

    nonisolated(unsafe) static var watchedParent: Int32 = 0

    /// KILL to this whole process group at once (round 2: a TERM phase left a
    /// window in which this process could end before escalating, leaving a
    /// descendant that ignores TERM). One system call; it ends this process too.
    private static func stopOwnGroup(_ parent: Int32) -> Never {
        FileHandle.standardError.write(Data("✖ selftest parent \(parent) is gone; stopping this selftest child and its group\n".utf8))
        _ = killpg(getpgrp(), SIGKILL)
        _exit(137)
    }
}
