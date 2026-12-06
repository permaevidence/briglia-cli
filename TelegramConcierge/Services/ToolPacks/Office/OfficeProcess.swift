import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Running LibreOffice as a recorded, bounded process group (plan §32.5, §32.6)
//
// The engine is the leader of a new process group. It is RECORDED before it
// runs a single instruction: on macOS it is spawned suspended (and its code
// can be checked against the detected app), on Linux it waits behind M1c's
// `__pack-gate` start gate; the caller's `record` writes the identity
// durably and only then is the child released. The run ends with the whole
// group stopped (TERM, KILL after the grace) and proven gone while the
// leader is still unreaped (so its group number cannot have been reused),
// then the leader is reaped.

/// The engine's identity, written into the run folder before it runs.
struct OfficeChildIdentity: Codable, Equatable, Sendable {
    var pid: Int32
    var pgid: Int32
    var start: UInt64
}

/// Set by the converter's (or launcher's) signal handlers; polled by the waiter.
final class OfficeCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int32 = 0
    func set(_ sig: Int32) { lock.lock(); if value == 0 { value = sig }; lock.unlock() }
    var received: Int32? { lock.lock(); defer { lock.unlock() }; return value == 0 ? nil : value }

    /// SIGTERM, SIGINT and SIGHUP set the flag instead of ending the process
    /// (the handlers live as long as the process).
    nonisolated(unsafe) private static var sources: [DispatchSourceSignal] = []
    func installHandlers(_ signals: [Int32] = [SIGTERM, SIGINT, SIGHUP]) {
        for s in signals {
            signal(s, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: s, queue: DispatchQueue.global())
            src.setEventHandler { [weak self] in self?.set(s) }
            src.resume()
            Self.sources.append(src)
        }
    }
}

enum OfficeProcess {
    enum Stdio { case files(URL), inherit }

    struct Result {
        enum End: Equatable {
            case exited(Int32), signaled(Int32)
            /// The normal deadline passed; the group was stopped.
            case timedOut
            /// A cancel signal arrived; the group was stopped (the leader's
            /// own status follows in `leaderEnd`).
            case cancelled(Int32)
            case notStarted(String)
            /// Recording or verification refused the child before it ran.
            case refused(String)
        }
        var end: End
        /// How the leader itself ended (also after a timeout or cancel).
        var leaderEnd: End?
        var seconds: Double
        var stdout: Data = Data()
        var stderr: Data = Data()
        /// Members that could not be proven gone (never empty means "left running").
        var survivors: [PackProcessInfo] = []
    }

    static var termGrace: TimeInterval = 5
    static var confirmWindow: TimeInterval = 10
    /// Production: keep stopping and checking until the group is proven
    /// gone. Selftests turn it off to observe a survivor.
    nonisolated(unsafe) static var waitForever = true

    /// Runs `exe args`. `record` sees the identity before the child runs and
    /// returns false to refuse it; `verify` (macOS) sees the suspended child.
    static func run(_ exe: String, _ args: [String], env: [String: String], cwd: String, stdio: Stdio,
                    deadline: TimeInterval?, cancel: OfficeCancel,
                    record: (OfficeChildIdentity) -> Bool, verify: ((pid_t) -> String?)? = nil) -> Result {
        let t0 = Date()
        var outPath: String?, errPath: String?
        if case .files(let dir) = stdio {
            outPath = dir.appendingPathComponent("stdout.txt").path
            errPath = dir.appendingPathComponent("stderr.txt").path
        }
        let started: (pid: pid_t, identity: OfficeChildIdentity)
        switch spawn(exe, args, env: env, cwd: cwd, outPath: outPath, errPath: errPath, record: record, verify: verify) {
        case .failure(let end): return Result(end: end, seconds: Date().timeIntervalSince(t0))
        case .success(let s): started = s
        }
        var r = wait(pid: started.pid, pgid: started.identity.pgid, deadline: deadline.map { t0.addingTimeInterval($0) }, cancel: cancel)
        r.seconds = Date().timeIntervalSince(t0)
        if let outPath { r.stdout = FileManager.default.contents(atPath: outPath) ?? Data() }
        if let errPath { r.stderr = FileManager.default.contents(atPath: errPath) ?? Data() }
        return r
    }

    enum Spawned { case success((pid: pid_t, identity: OfficeChildIdentity)), failure(Result.End) }

    // MARK: spawn

    private static func spawn(_ exe: String, _ args: [String], env: [String: String], cwd: String, outPath: String?, errPath: String?,
                              record: (OfficeChildIdentity) -> Bool, verify: ((pid_t) -> String?)?) -> Spawned {
        #if os(macOS)
        return spawnSuspended(exe, args, env: env, cwd: cwd, outPath: outPath, errPath: errPath, record: record, verify: verify)
        #else
        return spawnGated(exe, args, env: env, cwd: cwd, outPath: outPath, errPath: errPath, record: record)
        #endif
    }

    /// Our own unreaped child: its pid cannot have been reused.
    private static func killAndReap(_ pid: pid_t) {
        kill(pid, SIGKILL)
        var st: Int32 = 0
        while waitpid(pid, &st, 0) < 0 && errno == EINTR {}
    }

    private static func cStrings(_ a: [String]) -> [UnsafeMutablePointer<CChar>?] { a.map { strdup($0) } + [nil] }

    #if os(macOS)
    private static func spawnSuspended(_ exe: String, _ args: [String], env: [String: String], cwd: String, outPath: String?, errPath: String?,
                                       record: (OfficeChildIdentity) -> Bool, verify: ((pid_t) -> String?)?) -> Spawned {
        var fa: posix_spawn_file_actions_t? = nil
        var attr: posix_spawnattr_t? = nil
        posix_spawn_file_actions_init(&fa)
        posix_spawnattr_init(&attr)
        defer { posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&attr) }
        if let outPath, let errPath {
            posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_addopen(&fa, 1, outPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
            posix_spawn_file_actions_addopen(&fa, 2, errPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        } else {
            for fd: Int32 in 0...2 { posix_spawn_file_actions_addinherit_np(&fa, fd) }
        }
        posix_spawn_file_actions_addchdir_np(&fa, cwd)
        var defaultSigs = sigset_t(); sigfillset(&defaultSigs)
        var emptyMask = sigset_t(); sigemptyset(&emptyMask)
        posix_spawnattr_setsigdefault(&attr, &defaultSigs)
        posix_spawnattr_setsigmask(&attr, &emptyMask)
        posix_spawnattr_setpgroup(&attr, 0)
        let flags = Int16(POSIX_SPAWN_SETPGROUP) | Int16(POSIX_SPAWN_SETSIGDEF) | Int16(POSIX_SPAWN_SETSIGMASK)
            | Int16(POSIX_SPAWN_CLOEXEC_DEFAULT) | Int16(POSIX_SPAWN_START_SUSPENDED)
        posix_spawnattr_setflags(&attr, flags)
        let argv = cStrings([exe] + args)
        let envp = cStrings(env.map { "\($0.key)=\($0.value)" }.sorted())
        defer { for p in argv { free(p) }; for p in envp { free(p) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, exe, &fa, &attr, argv, envp)
        guard rc == 0 else { return .failure(.notStarted(String(cString: strerror(rc)))) }
        guard let start = RuntimeProcessIdentity.startTime(pid: pid) else {
            killAndReap(pid); return .failure(.refused("the engine's start time could not be read"))
        }
        let id = OfficeChildIdentity(pid: pid, pgid: pid, start: start)
        guard record(id) else { killAndReap(pid); return .failure(.refused("the engine could not be recorded")) }
        if let verify, let why = verify(pid) { killAndReap(pid); return .failure(.refused(why)) }
        kill(pid, SIGCONT)
        return .success((pid, id))
    }
    #else
    private static func spawnGated(_ exe: String, _ args: [String], env: [String: String], cwd: String, outPath: String?, errPath: String?,
                                   record: (OfficeChildIdentity) -> Bool) -> Spawned {
        func pipeCloexec() -> (r: Int32, w: Int32)? {
            var fds: [Int32] = [0, 0]
            guard pipe(&fds) == 0 else { return nil }
            for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            return (fds[0], fds[1])
        }
        guard let ready = pipeCloexec(), let release = pipeCloexec() else { return .failure(.notStarted("pipe failed")) }
        var fa = posix_spawn_file_actions_t()
        var attr = posix_spawnattr_t()
        posix_spawn_file_actions_init(&fa)
        posix_spawnattr_init(&attr)
        defer { posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&attr) }
        if let outPath, let errPath {
            posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_addopen(&fa, 1, outPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
            posix_spawn_file_actions_addopen(&fa, 2, errPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        }
        posix_spawn_file_actions_adddup2(&fa, ready.w, 3)
        posix_spawn_file_actions_adddup2(&fa, release.r, 4)
        var defaultSigs = sigset_t(); sigfillset(&defaultSigs)
        var emptyMask = sigset_t(); sigemptyset(&emptyMask)
        posix_spawnattr_setsigdefault(&attr, &defaultSigs)
        posix_spawnattr_setsigmask(&attr, &emptyMask)
        posix_spawnattr_setpgroup(&attr, 0)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP) | Int16(POSIX_SPAWN_SETSIGDEF) | Int16(POSIX_SPAWN_SETSIGMASK))
        let me = PackInstaller.selfPath
        let argv = cStrings([me, "__pack-gate", "--ready-fd", "3", "--release-fd", "4", "--cwd", cwd, "--", exe] + args)
        let envp = cStrings(env.map { "\($0.key)=\($0.value)" }.sorted())
        defer { for p in argv { free(p) }; for p in envp { free(p) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, me, &fa, &attr, argv, envp)
        close(ready.w); close(release.r)
        guard rc == 0 else { close(ready.r); close(release.w); return .failure(.notStarted(String(cString: strerror(rc)))) }
        func refuse(_ why: String) -> Spawned {
            close(release.w); close(ready.r)       // EOF: the gate exits 125 unexecuted
            killAndReap(pid)
            return .failure(.refused(why))
        }
        var line = ""
        let end = Date().addingTimeInterval(10)
        var byte: UInt8 = 0
        while Date() < end {
            var pfd = pollfd(fd: ready.r, events: Int16(POLLIN), revents: 0)
            let n = poll(&pfd, 1, 100)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { continue }
            let k = read(ready.r, &byte, 1)
            if k <= 0 { break }
            if byte == 0x0a { break }
            line.append(Character(UnicodeScalar(byte)))
        }
        let parts = line.split(separator: " ")
        guard parts.count == 4, parts[0] == "READY", Int32(parts[1]) == pid, Int32(parts[2]) == pid, getpgid(pid) == pid,
              let start = RuntimeProcessIdentity.startTime(pid: pid) else { return refuse("the engine's start gate did not report its identity") }
        let id = OfficeChildIdentity(pid: pid, pgid: pid, start: start)
        guard record(id) else { return refuse("the engine could not be recorded") }
        var go = StartGate.releaseByte
        _ = write(release.w, &go, 1)
        close(release.w); close(ready.r)
        return .success((pid, id))
    }
    #endif

    // MARK: waiting and stopping

    private static func decode(_ st: Int32) -> Result.End {
        let sig = st & 0x7f
        if sig == 0 { return .exited((st >> 8) & 0xff) }
        return .signaled(sig)
    }

    private static func wait(pid: pid_t, pgid: pid_t, deadline: Date?, cancel: OfficeCancel) -> Result {
        var st: Int32 = 0
        var outcome: Result.End?
        while true {
            // The leader exited: a zombie we have not reaped (its group number
            // stays ours until waitpid).
            if PackProcessTable.isZombie(pid) { break }
            if kill(pid, 0) != 0 && errno == ESRCH { break }
            if let sig = cancel.received { outcome = .cancelled(sig); break }
            if let deadline, Date() >= deadline { outcome = .timedOut; break }
            usleep(20_000)
        }
        // The group number is ours while the leader is unreaped. A helper's
        // return is not proof (§32.12): until the group is proven gone the
        // leader stays unreaped and the caller keeps its admission.
        var survivors = endGroup(pgid, leader: pid, firstSignal: outcome == nil ? SIGTERM : (cancelSignal(outcome) ?? SIGTERM))
        while !survivors.isEmpty && waitForever {
            usleep(500_000)
            _ = killpg(pgid, SIGKILL)
            survivors = endGroup(pgid, leader: pid, firstSignal: SIGKILL)
        }
        var leader: Result.End = .notStarted("not reaped")
        while true {
            let r = waitpid(pid, &st, 0)
            if r == pid { leader = decode(st); break }
            if r < 0 && errno != EINTR { break }
        }
        return Result(end: outcome ?? leader, leaderEnd: leader, seconds: 0, survivors: survivors)
    }

    private static func cancelSignal(_ e: Result.End?) -> Int32? {
        if case .cancelled(let s)? = e { return s }
        return nil
    }

    /// TERM (or the forwarded signal) while anything lives, KILL after the
    /// grace, then proof that nothing is left (§32.5).
    static func endGroup(_ pgid: pid_t, leader: pid_t, firstSignal: Int32) -> [PackProcessInfo] {
        func liveCount() -> Int? { PackProcessTable.liveMembers(of: pgid)?.count }
        if (liveCount() ?? 1) > 0 {
            _ = killpg(pgid, firstSignal)
            let end = Date().addingTimeInterval(termGrace)
            while Date() < end, (liveCount() ?? 1) > 0 { usleep(50_000) }
        }
        _ = killpg(pgid, SIGKILL)
        let end = Date().addingTimeInterval(confirmWindow)
        var last: [PackProcessInfo] = []
        repeat {
            switch PackProcessTable.proveGone(pgid, afterGroupKill: true) {
            case .gone: return []
            case .unknown: last = [PackProcessInfo(pid: pgid, ppid: getpid(), pgid: pgid, start: 0, zombie: false, command: "(process table unreadable)")]
            case .live(let l):
                // Our own unreaped leader is a zombie, never live; anything
                // else listed is left.
                last = l.filter { $0.pid != leader }
                if last.isEmpty { return [] }
            }
            usleep(100_000)
        } while Date() < end
        return last
    }
}

