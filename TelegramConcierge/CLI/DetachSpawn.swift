import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Hidden internal trampoline: start a program with a life of its own and
/// exit at once.
///
/// `briglia __detach-spawn -- /abs/program arg…` starts the program in a new
/// session and does not wait for it. Because this process ends right away,
/// the program's parent becomes the system's first process (launchd, init)
/// and not whoever ran the trampoline. The assistant starts the supervisor
/// for other assistants this way: the clean-up an assistant runs after an
/// in-place restart ends every direct child it finds with its whole tree,
/// and the supervisor and its assistants must not be among them.
///
/// The program inherits this process's standard descriptors (the caller
/// points them at a log file) and environment (the caller already removed
/// what an independent Briglia must not inherit).
struct DetachSpawn: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__detach-spawn",
        abstract: "Internal: start a program with a life of its own, then exit.",
        shouldDisplay: false
    )

    @Argument(parsing: .remaining)
    var argv: [String] = []

    func run() throws {
        guard let exe = argv.first, exe.hasPrefix("/") else {
            FileHandle.standardError.write(Data("briglia __detach-spawn: usage: briglia __detach-spawn -- /abs/path arg...\n".utf8))
            throw ExitCode(64)
        }
        var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cargs.append(nil)
        #if os(Linux)
        let setsidFlag: Int16 = 0x80          // glibc spawn.h, glibc >= 2.26
        var attr = posix_spawnattr_t()
        #else
        let setsidFlag: Int16 = 0x0400        // sys/spawn.h POSIX_SPAWN_SETSID
        var attr: posix_spawnattr_t? = nil
        #endif
        posix_spawnattr_init(&attr)
        // Clean signal state for the program (as the setsid trampoline).
        var defaultSigs = sigset_t()
        sigfillset(&defaultSigs)
        posix_spawnattr_setsigdefault(&attr, &defaultSigs)
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attr, &emptyMask)
        posix_spawnattr_setflags(&attr, setsidFlag | Int16(POSIX_SPAWN_SETSIGDEF) | Int16(POSIX_SPAWN_SETSIGMASK))
        var cenv: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") }
        cenv.append(nil)
        #if os(Linux)
        // Foundation leaves a socket of its own open in every child, and
        // sees the child's end only when nobody holds that socket. With it
        // in the program, whoever ran this would wait as long as that runs.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? [] {
            if let fd = Int32(name), fd > 2 { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        }
        #endif
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, exe, nil, &attr, cargs, cenv)
        posix_spawnattr_destroy(&attr)
        guard rc == 0 else {
            FileHandle.standardError.write(Data("briglia __detach-spawn: spawn \(exe) failed: \(String(cString: strerror(rc)))\n".utf8))
            Foundation.exit(127)
        }
        // Not waited for: the program is on its own from here.
        Foundation.exit(0)
    }
}
