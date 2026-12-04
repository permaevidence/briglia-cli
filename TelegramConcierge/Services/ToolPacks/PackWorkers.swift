import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Installer workers (plan §4.1 "Supervisor", r3-3, r4-2)
//
// Every external command of an install runs as a WORKER: the leader of a
// new process group, held behind a start gate (`__pack-gate`, the
// StartGate handshake of `__gate-exec`). The supervisor verifies the
// leader's pid, its start time and that pgid == pid, durably appends
// {pgid, leader pid+start, step} and the boot id to `.attempt.json`, and
// only then releases the gate. Bounds are enforced from outside the group:
// the step's deadline, then SIGTERM, SIGKILL after 5 s, and confirmation
// that the group is gone within 10 s; otherwise `survivors_unconfirmed`.
// Commands come from a closed list (`PackTool`).

/// The closed list of programs an installer may run (plus the pack's own
/// self-test members, which run from the candidate tree).
enum PackTool: String, CaseIterable {
    case tar, gzip, xz, unzip, hdiutil, ditto, lsof

    var candidates: [String] {
        switch self {
        case .tar: return ["/usr/bin/tar", "/bin/tar"]
        case .gzip: return ["/usr/bin/gzip", "/bin/gzip"]
        case .xz: return ["/usr/bin/xz", "/bin/xz"]
        case .unzip: return ["/usr/bin/unzip", "/bin/unzip"]
        case .hdiutil: return ["/usr/bin/hdiutil"]
        case .ditto: return ["/usr/bin/ditto"]
        case .lsof: return ["/usr/sbin/lsof", "/usr/bin/lsof", "/bin/lsof"]
        }
    }

    /// The first candidate that is a regular executable file (never a
    /// placeholder: none of these names is an Apple developer-tools shim, M0
    /// report §10).
    var path: String? {
        if let forced = PackSeams.env("BRIGLIA_PACK_TEST_MISSING_TOOL"), forced.split(separator: ",").contains(Substring(rawValue)) { return nil }
        for c in candidates {
            var st = stat()
            if stat(c, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, access(c, X_OK) == 0 { return c }
        }
        return nil
    }

    /// The Debian/Ubuntu package that provides it (Layer 1, §4.4).
    var linuxPackage: String {
        switch self {
        case .xz: return "xz-utils"
        case .lsof: return "lsof"
        default: return rawValue
        }
    }
}

/// One process as the installer reports it when it cannot prove it gone.
struct PackProcessInfo: Codable, Equatable, Sendable {
    var pid: Int32
    var ppid: Int32
    var pgid: Int32
    var start: UInt64
    var zombie: Bool
    var command: String
}

enum PackProcessTable {
    /// Selftest seam (development builds only): a substitute table; nil
    /// from the closure means "the table cannot be read".
    nonisolated(unsafe) static var overrideTable: (() -> [PackProcessInfo]?)?

    /// Every process (nil when the table cannot be read).
    static func all() -> [PackProcessInfo]? {
        if PackSeams.isDev, let o = overrideTable { return o() }
        return systemTable()
    }

    static func systemTable() -> [PackProcessInfo]? {
        #if os(Linux)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return nil }
        var out: [PackProcessInfo] = []
        for name in names {
            guard let pid = Int32(name), let stat = try? String(contentsOfFile: "/proc/\(name)/stat", encoding: .utf8),
                  let close = stat.range(of: ")", options: .backwards) else { continue }
            let f = stat[close.upperBound...].split(separator: " ")
            guard f.count > 19, let ppid = Int32(f[1]), let pgid = Int32(f[2]), let start = UInt64(f[19]) else { continue }
            out.append(PackProcessInfo(pid: pid, ppid: ppid, pgid: pgid, start: start, zombie: f[0] == "Z", command: ""))
        }
        return out
        #else
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 16)
        var actual = buffer.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &buffer, &actual, nil, 0) == 0 else { return nil }
        return buffer.prefix(actual / MemoryLayout<kinfo_proc>.stride).map { p in
            let tv = p.kp_proc.p_starttime
            return PackProcessInfo(pid: p.kp_proc.p_pid, ppid: p.kp_eproc.e_ppid, pgid: p.kp_eproc.e_pgid,
                                   start: UInt64(tv.tv_sec) &* 1_000_000 &+ UInt64(tv.tv_usec),
                                   zombie: Int32(p.kp_proc.p_stat) == SZOMB, command: "")
        }
        #endif
    }

    /// Live (non-zombie) members of a group, with command lines; nil when
    /// the table cannot be read (callers treat that as "may be alive").
    static func liveMembers(of pgid: Int32) -> [PackProcessInfo]? {
        guard let table = all() else { return nil }
        return table.filter { $0.pgid == pgid && !$0.zombie }.map { var p = $0; p.command = commandLine($0.pid); return p }
    }

    static func commandLine(_ pid: Int32) -> String {
        #if os(Linux)
        guard let d = FileManager.default.contents(atPath: "/proc/\(pid)/cmdline") else { return "" }
        return d.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.joined(separator: " ")
        #else
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return "" }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return "" }
        let argc = Int(buf[0]) | Int(buf[1]) << 8 | Int(buf[2]) << 16 | Int(buf[3]) << 24
        var i = 4
        while i < size && buf[i] != 0 { i += 1 }          // exec path
        while i < size && buf[i] == 0 { i += 1 }          // padding
        var args: [String] = []
        while args.count < argc && i < size {
            let s = i
            while i < size && buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[s..<i], as: UTF8.self))
            i += 1
        }
        return args.joined(separator: " ")
        #endif
    }

    /// Positively gone: no live member (zombies hold nothing), or ESRCH.
    /// nil: it cannot be established (never evidence of extinction).
    static func groupGone(_ pgid: Int32) -> Bool? {
        if overrideTable == nil || !PackSeams.isDev, killpg(pgid, 0) != 0 && errno == ESRCH { return true }
        guard let m = all() else { return nil }
        return !m.contains { $0.pgid == pgid && !$0.zombie }
    }

    /// macOS answers the whole table from one kernel snapshot
    /// (`KERN_PROC_ALL` under the process-list lock); Linux `/proc` is read
    /// process by process, so a scan can miss a process forked meanwhile.
    static var snapshotIsAtomic: Bool {
        #if os(Linux)
        return false
        #else
        return !(PackSeams.isDev && forceNonAtomicForTests)
        #endif
    }
    /// Selftest seam: the Linux proof rule on macOS.
    nonisolated(unsafe) static var forceNonAtomicForTests = false

    enum GroupState { case gone, live([PackProcessInfo]), unknown }

    /// Proof that a group holds no live process (round-2 review, C1).
    /// ESRCH is proof; an unreadable table is unknown. A scan with no live
    /// member is proof on an atomic table (macOS). On Linux it is proof
    /// only when the group's zombies are the same non-empty set over three
    /// scans spread over ≈ 1 s with no live member in any of them: a process
    /// that persists is listed by a later scan, and a fork chain fast enough
    /// to hide from every scan creates and exits processes, which changes
    /// that set. An empty, non-ESRCH group is never proof there.
    static func proveGone(_ pgid: Int32) -> GroupState {
        if !(PackSeams.isDev && overrideTable != nil), killpg(pgid, 0) != 0 && errno == ESRCH { return .gone }
        guard let t = all() else { return .unknown }
        let mine = t.filter { $0.pgid == pgid }
        let live = mine.filter { !$0.zombie }
        if !live.isEmpty { return .live(live.map { var p = $0; p.command = commandLine($0.pid); return p }) }
        if snapshotIsAtomic { return .gone }
        let zombies = Set(mine.map(\.pid))
        guard !zombies.isEmpty else {
            return .live([PackProcessInfo(pid: pgid, ppid: 0, pgid: pgid, start: 0, zombie: false,
                                          command: "(the group exists but no member could be listed)")])
        }
        for _ in 0..<3 {
            usleep(350_000)
            if killpg(pgid, 0) != 0 && errno == ESRCH { return .gone }
            guard let t2 = all() else { return .unknown }
            let m2 = t2.filter { $0.pgid == pgid }
            let l2 = m2.filter { !$0.zombie }
            if !l2.isEmpty { return .live(l2.map { var p = $0; p.command = commandLine($0.pid); return p }) }
            if Set(m2.map(\.pid)) != zombies {
                return .live([PackProcessInfo(pid: pgid, ppid: 0, pgid: pgid, start: 0, zombie: false,
                                              command: "(the group changed while it was being checked)")])
            }
        }
        return .gone
    }

    /// Our own child has exited but is not reaped yet (a zombie): its pid,
    /// and so its group number, cannot be reused until we reap it.
    static func isZombie(_ pid: Int32) -> Bool {
        #if os(Linux)
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let close = stat.range(of: ")", options: .backwards) else { return false }
        return stat[close.upperBound...].split(separator: " ").first == "Z"
        #else
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
        return Int32(info.kp_proc.p_stat) == SZOMB
        #endif
    }
}

// MARK: - The gate trampoline (dispatched first in main)

enum PackGate {
    /// `briglia __pack-gate --ready-fd R --release-fd W [--cwd DIR] -- /abs/program args…`
    static func main(_ args: [String]) -> Never {
        var readyFd: Int32 = -1, releaseFd: Int32 = -1
        var cwd: String?
        var i = 0
        while i < args.count, args[i] != "--" {
            if args[i] == "--ready-fd", i + 1 < args.count { readyFd = Int32(args[i + 1]) ?? -1; i += 2; continue }
            if args[i] == "--release-fd", i + 1 < args.count { releaseFd = Int32(args[i + 1]) ?? -1; i += 2; continue }
            if args[i] == "--cwd", i + 1 < args.count { cwd = args[i + 1]; i += 2; continue }
            i += 1
        }
        let argv = i < args.count ? Array(args[(i + 1)...]) : []
        guard readyFd >= 0, releaseFd >= 0, let exe = argv.first, exe.hasPrefix("/") else {
            FileHandle.standardError.write(Data("briglia __pack-gate: usage: --ready-fd R --release-fd W -- /abs/program args\n".utf8))
            exit(64)
        }
        var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cargs.append(nil)
        StartGate.awaitRelease(readyFd: readyFd, releaseFd: releaseFd)
        if let cwd, chdir(cwd) != 0 {
            FileHandle.standardError.write(Data("briglia __pack-gate: cannot enter \(cwd): \(String(cString: strerror(errno)))\n".utf8))
            exit(126)
        }
        // Nothing of the installer leaks into the command: every descriptor
        // above stderr is closed (the install lock is close-on-exec anyway).
        closeInheritedDescriptors()
        execv(exe, cargs)
        FileHandle.standardError.write(Data("briglia __pack-gate: exec \(exe) failed: \(String(cString: strerror(errno)))\n".utf8))
        exit(127)
    }

    /// Every open descriptor above stderr, from the kernel's own list
    /// (`/dev/fd`, `/proc/self/fd`), else the whole table size.
    static func closeInheritedDescriptors() {
        #if os(Linux)
        let dir = "/proc/self/fd"
        #else
        let dir = "/dev/fd"
        #endif
        if let names = try? FileManager.default.contentsOfDirectory(atPath: dir) {
            for fd in names.compactMap({ Int32($0) }) where fd > 2 { close(fd) }
            return
        }
        let maxFd = Int32(clamping: Int(getdtablesize()))
        if maxFd > 3 { for fd in 3..<maxFd { close(fd) } }
    }
}

// MARK: - Running one worker

struct PackWorkerSpec {
    var step: String
    var argv: [String]
    var cwd: String
    var env: [String: String]
    var deadline: TimeInterval
    /// stdout as a stream (a listing reads a decompressor here); nil =
    /// captured into a bounded tail like stderr.
    var stdoutConsumer: ((Int32) throws -> Void)?
    /// Called every 2 s while the worker runs (the expansion poll);
    /// returning a reason stops the group.
    var poll: (() -> String?)?
}

struct PackWorkerResult {
    enum End: Equatable {
        case exited(Int32), signaled(Int32), timedOut, cancelled, aborted(String), notStarted(String)
    }
    var end: End
    var stdoutTail: String
    var stderrTail: String
    var survivors: [PackProcessInfo]
    var consumerError: Error?
    var groupConfirmedGone: Bool { survivors.isEmpty }
    var succeeded: Bool { end == .exited(0) && survivors.isEmpty && consumerError == nil }
}

/// The supervisor's side of every worker. Owned by one install attempt.
final class PackWorkerRunner {
    let lock: PackInstallLock
    let selfPath: String
    /// Polled often; true stops the current worker (cancel requests,
    /// coordinator death, SIGTERM).
    let shouldCancel: () -> Bool
    static var termGrace: TimeInterval { windows.0 }
    static var confirmWindow: TimeInterval { windows.1 }
    static let startupDeadline: TimeInterval = 10
    /// `BRIGLIA_PACK_TEST_KILL_WINDOWS=<grace>,<confirm>` (development builds).
    static var windows: (TimeInterval, TimeInterval) {
        if let v = PackSeams.env("BRIGLIA_PACK_TEST_KILL_WINDOWS") {
            let p = v.split(separator: ",").compactMap { Double($0) }
            if p.count == 2 { return (p[0], p[1]) }
        }
        return (5, 10)
    }
    /// Every process any worker of this attempt left that could not be
    /// proven gone. Non-empty: nothing of the attempt may be cleaned up or
    /// published, whatever error ends the attempt (round-1 review, R4).
    private(set) var unconfirmed: [PackProcessInfo] = []

    /// The record every worker group is appended to before release: the
    /// pin's `attempt.json`, or a parked attempt's record during recovery.
    let record: URL

    init(lock: PackInstallLock, selfPath: String, record: URL? = nil, shouldCancel: @escaping () -> Bool) {
        self.lock = lock; self.selfPath = selfPath; self.shouldCancel = shouldCancel
        self.record = record ?? PackStorePaths.pinFile(lock.ref, "attempt.json")
    }

    private static func cloexecPipe() -> (r: Int32, w: Int32)? {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return nil }
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        return (fds[0], fds[1])
    }

    // swiftlint:disable:next function_body_length
    func run(_ spec: PackWorkerSpec) -> PackWorkerResult {
        var spec = spec
        // `BRIGLIA_PACK_TEST_WORKER_WRAP=<step>`: the step leaves a child
        // behind in its group (development builds; survivor tests).
        if PackSeams.env("BRIGLIA_PACK_TEST_WORKER_WRAP") == spec.step {
            spec.argv = ["/bin/sh", "-c", "/bin/sleep 300 >/dev/null 2>&1 </dev/null & exec \"$@\"", "wrap"] + spec.argv
        }
        let r = runUnwrapped(spec)
        unconfirmed += r.survivors
        return r
    }

    private func runUnwrapped(_ spec: PackWorkerSpec) -> PackWorkerResult {
        func notStarted(_ why: String) -> PackWorkerResult {
            PackWorkerResult(end: .notStarted(why), stdoutTail: "", stderrTail: "", survivors: [], consumerError: nil)
        }
        guard let ready = Self.cloexecPipe(), let release = Self.cloexecPipe(),
              let out = Self.cloexecPipe(), let err = Self.cloexecPipe() else { return notStarted("pipe failed") }
        var args = [selfPath, "__pack-gate", "--ready-fd", "3", "--release-fd", "4", "--cwd", spec.cwd, "--"] + spec.argv
        var cargs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cargs.append(nil)
        defer { for p in cargs { free(p) } }
        var envList = spec.env.map { "\($0.key)=\($0.value)" }
        envList.sort()
        var cenv: [UnsafeMutablePointer<CChar>?] = envList.map { strdup($0) }
        cenv.append(nil)
        defer { for p in cenv { free(p) } }
        args.removeAll()

        #if os(Linux)
        var actions = posix_spawn_file_actions_t()
        var attr = posix_spawnattr_t()
        #else
        var actions: posix_spawn_file_actions_t? = nil
        var attr: posix_spawnattr_t? = nil
        #endif
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attr)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attr) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, out.w, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, err.w, STDERR_FILENO)
        // Fixed child descriptors for the gate (dup2 clears close-on-exec);
        // the trampoline closes every other descriptor above 2 before exec.
        posix_spawn_file_actions_adddup2(&actions, ready.w, 3)
        posix_spawn_file_actions_adddup2(&actions, release.r, 4)
        var defaultSigs = sigset_t()
        sigfillset(&defaultSigs)
        posix_spawnattr_setsigdefault(&attr, &defaultSigs)
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attr, &emptyMask)
        let flags = Int16(POSIX_SPAWN_SETSIGDEF) | Int16(POSIX_SPAWN_SETSIGMASK) | Int16(POSIX_SPAWN_SETPGROUP)
        posix_spawnattr_setpgroup(&attr, 0)
        posix_spawnattr_setflags(&attr, flags)
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, selfPath, &actions, &attr, cargs, cenv)
        close(ready.w); close(release.r); close(out.w); close(err.w)
        guard rc == 0 else {
            close(ready.r); close(release.w); close(out.r); close(err.r)
            return notStarted("spawn failed: \(String(cString: strerror(rc)))")
        }
        // A refusal closes the release pipe unwritten: the trampoline exits
        // 125 without executing anything.
        func refuse(_ why: String) -> PackWorkerResult {
            close(release.w); close(ready.r)
            var st: Int32 = 0
            var reaped = false
            // Our own unreaped child: its pid cannot have been reused, so
            // killing it is safe. EOF on the release pipe makes it exit 125;
            // SIGKILL if it does not.
            for (wait, sig) in [(5.0, SIGKILL), (5.0, Int32(0))] {
                let end = Date().addingTimeInterval(wait)
                while Date() < end {
                    let r = waitpid(pid, &st, WNOHANG)
                    if r == pid || (r < 0 && errno == ECHILD) { reaped = true; break }
                    usleep(20_000)
                }
                if reaped || sig == 0 { break }
                kill(pid, sig)
            }
            close(out.r); close(err.r)
            if !reaped {
                let leftover = PackProcessInfo(pid: pid, ppid: getpid(), pgid: pid, start: RuntimeProcessIdentity.startTime(pid: pid) ?? 0,
                                               zombie: false, command: "(installer gate for \(spec.step))")
                return PackWorkerResult(end: .notStarted(why), stdoutTail: "", stderrTail: "", survivors: [leftover], consumerError: nil)
            }
            return notStarted(why)
        }
        guard let line = Self.readLine(ready.r, deadline: Self.startupDeadline) else { return refuse("the worker did not report READY within 10 s") }
        close(ready.r)
        let parts = line.split(separator: " ")
        guard parts.count == 4, parts[0] == "READY", let rpid = Int32(parts[1]), let rpgid = Int32(parts[2]),
              rpid == pid, rpgid == pid, getpgid(pid) == pid,
              let start = RuntimeProcessIdentity.startTime(pid: pid) else { return refuse("the worker's identity does not match (pid, group)") }
        do {
            try PackSupervisorRecords.appendWorker(lock, PackAttemptRecord.WorkerGroup(pgid: pid, leaderPid: pid, leaderStart: start, step: spec.step),
                                                   record: record)
        } catch {
            return refuse("could not record the worker group: \(error)")
        }
        PackSeams.crash("worker-recorded")
        PackSeams.crash("worker-recorded-\(spec.step)")
        var byte = StartGate.releaseByte
        _ = write(release.w, &byte, 1)
        close(release.w)
        return supervise(pid: pid, start: start, outR: out.r, errR: err.r, spec: spec)
    }

    private static func readLine(_ fd: Int32, deadline: TimeInterval) -> String? {
        var buf = [UInt8]()
        let end = Date().addingTimeInterval(deadline)
        var byte: UInt8 = 0
        while Date() < end, buf.count < 256 {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = poll(&pfd, 1, 50)
            if rc < 0 { if errno == EINTR { continue }; return nil }
            if rc == 0 { continue }
            let n = read(fd, &byte, 1)
            if n == 1 { if byte == 0x0a { return String(decoding: buf, as: UTF8.self) }; buf.append(byte); continue }
            if n == 0 { return nil }
            if errno == EINTR || errno == EAGAIN { continue }
            return nil
        }
        return nil
    }

    // swiftlint:disable:next function_body_length
    private func supervise(pid: Int32, start: UInt64, outR: Int32, errR: Int32, spec: PackWorkerSpec) -> PackWorkerResult {
        let deadline = Date().addingTimeInterval(spec.deadline)
        let errTail = PackTail()
        let outTail = PackTail()
        // stderr (and stdout without a consumer) drain on their own threads,
        // so the worker never blocks on a full pipe.
        let drains = DispatchGroup()
        func drain(_ fd: Int32, into tail: PackTail) {
            drains.enter()
            Thread.detachNewThread {
                var buf = [UInt8](repeating: 0, count: 65_536)
                while true {
                    let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                    if n > 0 { tail.append(buf[0..<n]); continue }
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                close(fd)
                drains.leave()
            }
        }
        drain(errR, into: errTail)
        if let consumer = spec.stdoutConsumer {
            drains.enter()
            let box = PackErrorBox()
            Thread.detachNewThread {
                do { try consumer(outR) } catch { box.error = error }
                // Drain whatever the consumer left, so the worker can exit.
                var buf = [UInt8](repeating: 0, count: 65_536)
                while true {
                    let n = buf.withUnsafeMutableBytes { read(outR, $0.baseAddress, $0.count) }
                    if n > 0 || (n < 0 && errno == EINTR) { continue }
                    break
                }
                close(outR)
                drains.leave()
            }
            return waitAndConfirm(pid: pid, start: start, spec: spec, deadline: deadline, outTail: outTail,
                                  errTail: errTail, drains: drains, box: box)
        }
        drain(outR, into: outTail)
        return waitAndConfirm(pid: pid, start: start, spec: spec, deadline: deadline, outTail: outTail,
                              errTail: errTail, drains: drains, box: nil)
    }

    // swiftlint:disable:next function_parameter_count
    private func waitAndConfirm(pid: Int32, start: UInt64, spec: PackWorkerSpec, deadline: Date, outTail: PackTail,
                                errTail: PackTail, drains: DispatchGroup, box: PackErrorBox?) -> PackWorkerResult {
        var stop: PackWorkerResult.End?
        var nextPoll = Date().addingTimeInterval(2)
        // The leader is never reaped before its group is settled: while it is
        // an unreaped zombie its pid, and so the group number, cannot be
        // reused, which is what gives us authority over the members
        // (round-1 review, R5).
        while !PackProcessTable.isZombie(pid) {
            // Gone without a zombie (auto-reaped: never with our SIGCHLD
            // default) ends the wait too.
            if kill(pid, 0) != 0 && errno == ESRCH { break }
            if shouldCancel() { stop = .cancelled }
            else if Date() >= deadline { stop = .timedOut }
            else if let box, box.error != nil { stop = .aborted("\(box.error!)") }
            else if Date() >= nextPoll {
                nextPoll = Date().addingTimeInterval(2)
                if let reason = spec.poll?() { stop = .aborted(reason) }
            }
            if stop != nil { break }
            usleep(20_000)
        }
        let survivors = endGroup(pid)
        // Reap only a leader that has exited; an unkillable one stays ours.
        var status: Int32 = 0
        var reaped = false
        let reapBy = Date().addingTimeInterval(2)
        while Date() < reapBy {
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid || (r < 0 && errno == ECHILD) { reaped = true; break }
            usleep(20_000)
        }
        _ = drains.wait(timeout: .now() + (reaped ? 5 : 0.5))
        var all = survivors
        if !reaped && !all.contains(where: { $0.pid == pid }) {
            all.append(PackProcessInfo(pid: pid, ppid: getpid(), pgid: pid, start: start, zombie: false,
                                       command: PackProcessTable.commandLine(pid)))
        }
        let end: PackWorkerResult.End
        if let stop { end = stop }
        else if !reaped { end = .aborted("the worker could not be reaped") }
        else {
            let sig = status & 0x7f
            end = sig != 0 ? .signaled(sig) : .exited((status >> 8) & 0xff)
        }
        return PackWorkerResult(end: end, stdoutTail: outTail.text, stderrTail: errTail.text, survivors: all,
                                consumerError: box?.error)
    }

    /// Ends the group while the leader is still unreaped (alive or a
    /// zombie), so the group number is still ours: SIGTERM and the grace
    /// when members are listed, then ALWAYS a group SIGKILL (a group signal
    /// reaches every member, also one being forked, so the scans after it
    /// are complete), then proof of extinction within the confirmation
    /// window. Returns what could not be proven gone.
    private func endGroup(_ pgid: Int32) -> [PackProcessInfo] {
        func unknown() -> [PackProcessInfo] {
            [PackProcessInfo(pid: pgid, ppid: getpid(), pgid: pgid, start: 0, zombie: false, command: "(process table unreadable)")]
        }
        if PackSeams.env("BRIGLIA_PACK_TEST_NOKILL") != nil {   // an unkillable worker (tests)
            guard let l = PackProcessTable.liveMembers(of: pgid) else { return unknown() }
            return l
        }
        if let first = PackProcessTable.liveMembers(of: pgid), !first.isEmpty {
            killpg(pgid, SIGTERM)
            let end = Date().addingTimeInterval(Self.termGrace)
            while Date() < end {
                guard let now = PackProcessTable.liveMembers(of: pgid) else { break }
                if now.isEmpty { break }
                usleep(50_000)
            }
        }
        killpg(pgid, SIGKILL)
        let end = Date().addingTimeInterval(Self.confirmWindow)
        var last: [PackProcessInfo] = unknown()
        repeat {
            switch PackProcessTable.proveGone(pgid) {
            case .gone: return []
            case .unknown: last = unknown()
            case .live(let l): last = l
            }
            usleep(100_000)
        } while Date() < end
        return last
    }
}

final class PackTail: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = [UInt8]()
    static let limit = 2048
    func append(_ s: ArraySlice<UInt8>) {
        lock.lock(); defer { lock.unlock() }
        bytes.append(contentsOf: s)
        if bytes.count > Self.limit * 2 { bytes.removeFirst(bytes.count - Self.limit) }
    }
    var text: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: bytes.suffix(Self.limit), as: UTF8.self)
    }
}

final class PackErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?
    var error: Error? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
