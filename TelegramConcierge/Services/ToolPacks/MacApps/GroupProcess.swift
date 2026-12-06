import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// All platforms since M5a: the headless-shell HTML→PDF engine (plan §31)
// runs on macOS and Linux.
/// Runs one program as the leader of a new process group, with stdin from
/// /dev/null and stdout/stderr into files (no pipe can fill and stall it),
/// bounded by a deadline after which the whole group is stopped (TERM, KILL
/// after 5 s). After the leader exits, members it left behind in its group
/// (its own descendants) are stopped too. Used for Chrome renders and the
/// WebKit helper (§26.4, §27.2).
enum GroupProcess {
    struct Result {
        enum End: Equatable { case exited(Int32), signaled(Int32), timedOut, cancelled, notStarted(String), refused(String) }
        var end: End
        var seconds: Double
        var stdout: Data
        var stderr: Data
    }

    /// `verify`, when given, sees the child after exec but before it runs a
    /// single instruction (spawned suspended, macOS): a non-nil answer kills
    /// the group and the run ends as `.refused`.
    static func run(_ exe: String, _ args: [String], env: [String: String], cwd: String, deadline: TimeInterval,
                    outputDir: URL, verify: ((pid_t) -> String?)? = nil) -> Result {
        let t0 = Date()
        let outPath = outputDir.appendingPathComponent("stdout-\(UUID().uuidString)").path
        let errPath = outputDir.appendingPathComponent("stderr-\(UUID().uuidString)").path
        defer { unlink(outPath); unlink(errPath) }
        #if os(Linux)
        var fa = posix_spawn_file_actions_t()
        var attr = posix_spawnattr_t()
        #else
        var fa: posix_spawn_file_actions_t? = nil
        var attr: posix_spawnattr_t? = nil
        #endif
        posix_spawn_file_actions_init(&fa)
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fa, 1, outPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_addopen(&fa, 2, errPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        #if os(macOS)
        posix_spawn_file_actions_addchdir_np(&fa, cwd)
        let program = exe, programArgs = args
        #else
        // glibc's chdir file action is not part of Swift's Glibc module on
        // every supported release: `env -C` enters the folder, then execs
        // the program in the same process (same pid, same group).
        let program = "/usr/bin/env", programArgs = ["-C", cwd, "--", exe] + args
        #endif
        posix_spawnattr_init(&attr)
        var defaultSigs = sigset_t(); sigfillset(&defaultSigs)
        var emptyMask = sigset_t(); sigemptyset(&emptyMask)
        posix_spawnattr_setsigdefault(&attr, &defaultSigs)
        posix_spawnattr_setsigmask(&attr, &emptyMask)
        posix_spawnattr_setpgroup(&attr, 0)
        var flags = Int16(POSIX_SPAWN_SETPGROUP) | Int16(POSIX_SPAWN_SETSIGDEF) | Int16(POSIX_SPAWN_SETSIGMASK)
        #if os(macOS)
        flags |= Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
        if verify != nil { flags |= Int16(POSIX_SPAWN_START_SUSPENDED) }
        #endif
        posix_spawnattr_setflags(&attr, flags)
        let argv = ([program] + programArgs).map { strdup($0) } + [nil]
        let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, program, &fa, &attr, argv, envp)
        posix_spawn_file_actions_destroy(&fa)
        posix_spawnattr_destroy(&attr)
        guard rc == 0 else {
            return Result(end: .notStarted(String(cString: strerror(rc))), seconds: 0, stdout: Data(), stderr: Data())
        }
        if let verify {
            if let refusal = verify(pid) {
                killpg(pid, SIGKILL)
                var status: Int32 = 0
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
                stopGroup(pid)
                return Result(end: .refused(refusal), seconds: Date().timeIntervalSince(t0), stdout: Data(), stderr: Data())
            }
            kill(pid, SIGCONT)
        }
        let end = wait(pid, until: t0.addingTimeInterval(deadline))
        stopGroup(pid)
        func read(_ p: String) -> Data { FileManager.default.contents(atPath: p) ?? Data() }
        return Result(end: end, seconds: Date().timeIntervalSince(t0), stdout: read(outPath), stderr: read(errPath))
    }

    /// Set from a signal source of the command (`__html-pdf`): a running
    /// group is stopped and reaped like at the deadline, then the caller
    /// cleans up and exits (round-1 review, P2: cancellation).
    private static let cancelLock = NSLock()
    nonisolated(unsafe) private static var cancelFlag = false
    static var cancelRequested: Bool {
        get { cancelLock.lock(); defer { cancelLock.unlock() }; return cancelFlag }
        set { cancelLock.lock(); cancelFlag = newValue; cancelLock.unlock() }
    }

    private static func wait(_ pid: pid_t, until deadline: Date) -> Result.End {
        var status: Int32 = 0
        while true {
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid { return decode(status) }
            if r < 0 && errno != EINTR { return .exited(-1) }
            let cancelled = cancelRequested
            if cancelled || Date() >= deadline {
                killpg(pid, SIGTERM)
                let hard = Date().addingTimeInterval(5)
                while Date() < hard {
                    if waitpid(pid, &status, WNOHANG) == pid { return cancelled ? .cancelled : .timedOut }
                    usleep(50_000)
                }
                killpg(pid, SIGKILL)
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
                return cancelled ? .cancelled : .timedOut
            }
            usleep(20_000)
        }
    }

    private static func decode(_ status: Int32) -> Result.End {
        let sig = status & 0x7f
        return sig == 0 ? .exited((status >> 8) & 0xff) : .signaled(sig)
    }

    /// Members the leader left in its own group are its descendants (the
    /// group was created with it and is ours while we run): stop them and
    /// confirm the group is gone (bounded).
    static func stopGroup(_ pgid: pid_t) {
        guard killpg(pgid, 0) == 0 else { return }
        killpg(pgid, SIGTERM)
        let hard = Date().addingTimeInterval(5)
        while Date() < hard, killpg(pgid, 0) == 0 { usleep(50_000) }
        if killpg(pgid, 0) == 0 { killpg(pgid, SIGKILL) }
        let confirm = Date().addingTimeInterval(10)
        while Date() < confirm, killpg(pgid, 0) == 0 { usleep(50_000) }
    }

    /// `true` once the group has no member left.
    static func groupGone(_ pgid: pid_t) -> Bool { killpg(pgid, 0) != 0 && errno == ESRCH }
}
