import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Selftests: a child started with `posix_spawn` (so descriptor 2 can be
/// closed at its start, which `Process` cannot do), stdin written from
/// `input` and closed, stdout captured to its end, stderr closed or a pipe
/// read on demand. It starts as a launcher starts Briglia: every signal at
/// its default and none blocked (a selftest's own signal sources leave
/// signals ignored or blocked here, which a child would otherwise inherit).
final class ChildProcess {
    let pid: pid_t
    private let outFD: Int32
    private let errFD: Int32
    private var errBuffer = Data()
    private var stderrData = Data()
    var stderrText: String { String(decoding: stderrData, as: UTF8.self) }

    init?(_ argv: [String], input: String?, extra: [String: String], closedStderr: Bool) {
        var toChild: [Int32] = [-1, -1], fromChild: [Int32] = [-1, -1], errPipe: [Int32] = [-1, -1]
        guard pipe(&toChild) == 0, pipe(&fromChild) == 0 else { return nil }
        if !closedStderr { guard pipe(&errPipe) == 0 else { return nil } }
        #if os(Linux)
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        #else
        var actions: posix_spawn_file_actions_t? = nil
        var attributes: posix_spawnattr_t? = nil
        #endif
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        var defaults = sigset_t()
        sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var unblocked = sigset_t()
        sigemptyset(&unblocked)
        posix_spawnattr_setsigmask(&attributes, &unblocked)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF) | Int16(POSIX_SPAWN_SETSIGMASK))
        posix_spawn_file_actions_adddup2(&actions, toChild[0], 0)
        posix_spawn_file_actions_adddup2(&actions, fromChild[1], 1)
        if closedStderr { posix_spawn_file_actions_addclose(&actions, 2) } else { posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2) }
        for fd in toChild + fromChild + errPipe where fd >= 0 { posix_spawn_file_actions_addclose(&actions, fd) }
        var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        let environment = ProcessInfo.processInfo.environment.merging(extra) { $1 }
        var cenv: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for pointer in cargs { free(pointer) }; for pointer in cenv { free(pointer) } }
        var child: pid_t = 0
        let rc = posix_spawn(&child, argv[0], &actions, &attributes, &cargs, &cenv)
        close(toChild[0]); close(fromChild[1]); if errPipe[1] >= 0 { close(errPipe[1]) }
        guard rc == 0 else {
            close(toChild[1]); close(fromChild[0]); if errPipe[0] >= 0 { close(errPipe[0]) }
            return nil
        }
        pid = child
        outFD = fromChild[0]
        errFD = errPipe[0]
        if let input { _ = input.withCString { write(toChild[1], $0, strlen($0)) } }
        close(toChild[1])
    }

    /// The first stderr line that decodes as a JSON object matching
    /// `matches`, within `seconds` (a pipe only).
    func stderrJSON(within seconds: Double, _ matches: ([String: Any]) -> Bool) -> [String: Any]? {
        guard errFD >= 0 else { return nil }
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            while let range = errBuffer.firstRange(of: Data([10])) {
                let line = errBuffer[..<range.lowerBound]
                errBuffer.removeSubrange(..<range.upperBound)
                if let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any], matches(object) { return object }
            }
            let left = deadline.timeIntervalSinceNow
            if left <= 0 { return nil }
            var pfd = pollfd(fd: errFD, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, Int32(min(left, 1) * 1000)) >= 0 else { return nil }
            if pfd.revents == 0 { continue }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = read(errFD, &chunk, chunk.count)
            if n <= 0 { return nil }
            errBuffer.append(contentsOf: chunk.prefix(n))
            stderrData.append(contentsOf: chunk.prefix(n))
        }
    }

    /// Both streams to EOF (one shared deadline), and the
    /// exit status (a signal's number plus 128).
    func finish(within seconds: Double = 60) -> (status: Int32, output: String) {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        defer {
            close(outFD)
            if errFD >= 0 { close(errFD) }
        }
        var fds = [pollfd(fd: outFD, events: Int16(POLLIN), revents: 0)]
        if errFD >= 0 { fds.append(pollfd(fd: errFD, events: Int16(POLLIN), revents: 0)) }
        var status: Int32 = 0
        var exited = false
        while true {
            if !exited {
                let result = waitpid(pid, &status, WNOHANG)
                if result < 0 && errno != EINTR { return (-1, String(decoding: data, as: UTF8.self)) }
                exited = result == pid
            }
            let left = deadline - ProcessInfo.processInfo.systemUptime
            if left <= 0 { break }
            if !fds.contains(where: { $0.fd >= 0 }) {
                if exited { break }
                usleep(1_000)   // both streams closed before the child exited
                continue
            }
            // After exit, drain all buffered bytes without waiting for a
            // descendant that inherited a pipe to close its copy.
            for i in fds.indices { fds[i].revents = 0 }
            let ready = poll(&fds, nfds_t(fds.count), exited ? 0 : Int32(min(left, 0.5) * 1000))
            if ready == 0 && exited { break }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            for i in fds.indices where fds[i].fd >= 0 && fds[i].revents != 0 {
                let fd = fds[i].fd
                let n = read(fd, &chunk, chunk.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 {
                    fds[i].fd = -1   // ignored by poll from now on
                    continue
                }
                if fd == outFD { data.append(contentsOf: chunk.prefix(n)) } else { stderrData.append(contentsOf: chunk.prefix(n)) }
            }
        }
        if !exited {
            kill(pid, SIGKILL)
            while waitpid(pid, &status, 0) < 0 {
                if errno != EINTR { return (-1, String(decoding: data, as: UTF8.self)) }
            }
        }
        let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return (code, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// Selftests: another process's open descriptors and the paths they name
/// (macOS `proc_pidinfo`/`proc_pidfdinfo`; Linux `/proc/<pid>/fd`).
enum ProcessDescriptors {
    static func list(_ pid: pid_t) -> [Int32] {
        #if os(Linux)
        return ((try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/fd")) ?? []).compactMap { Int32($0) }.sorted()
        #else
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 4)
        let got = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard got > 0 else { return [] }
        return fds.prefix(Int(got) / stride).filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) }.map(\.proc_fd).sorted()
        #endif
    }

    static func path(_ pid: pid_t, _ fd: Int32) -> String? {
        #if os(Linux)
        return try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/fd/\(fd)")
        #else
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvip.vip_path) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        #endif
    }
}
