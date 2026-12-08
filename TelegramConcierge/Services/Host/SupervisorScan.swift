import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Whether the supervisor for other assistants (`briglia daemon --all`)
/// runs for this user and this installation, for `setup-api discover` and
/// `host_status`. Read-only and spawn-free: the process table, the arguments
/// of this program's processes and which files they hold open; the
/// supervisor's lock is never opened or taken (a look at it can collide with
/// a supervisor that takes it at that moment). Nothing else
/// reads this: the restart clean-up (`LeftoverChildSweep`) is the released
/// one and knows nothing of a supervisor, which is started with a life of
/// its own (`AssistantControl.spawnSupervisor`, `__detach-spawn`) and is
/// never a child of an assistant.
enum SupervisorScan {
    /// How this program runs the supervisor for other assistants: the
    /// program, the default profile's option if it is given
    /// (`--profile default`, `--profile=default`: the CLI takes it off
    /// before the command), then the subcommand `daemon` with the option
    /// `--all` among its options; or one of this program's detaching
    /// trampolines around that (`<program> __setsid-exec -- <program>
    /// daemon … --all …`, the same with `__detach-spawn`), whose target must
    /// name this program by its own file name. Its assistants are started
    /// with `--profile <name> daemon`, never with `--all`. `runsOwnProgram`:
    /// the process itself runs this program (it then stands for the first
    /// word, never for a trampoline's target).
    static func isSupervisorInvocation(_ words: [String], ownName: String, runsOwnProgram: Bool = false) -> Bool {
        guard words.count >= 2, runsOwnProgram || URL(fileURLWithPath: words[0]).lastPathComponent == ownName else { return false }
        var rest = Array(words.dropFirst())
        if rest.count >= 2, rest[0] == "--profile", rest[1] == AssistantProfile.defaultName {
            rest.removeFirst(2)
        } else if rest.first == "--profile=" + AssistantProfile.defaultName {
            rest.removeFirst()
        }
        guard let command = rest.first else { return false }
        if command == "daemon" { return rest.dropFirst().contains("--all") }
        if command == "__setsid-exec" || command == "__detach-spawn", rest.count >= 3, rest[1] == "--" {
            return isSupervisorInvocation(Array(rest.dropFirst(2)), ownName: ownName)
        }
        return false
    }

    /// Whether a supervisor for other assistants runs for this user and
    /// this installation now: a process of this user that runs this
    /// program, whose arguments are its supervisor invocation
    /// (`isSupervisorInvocation`), and that holds this installation's
    /// supervisor lock open (`holds`: the very file, by device and inode,
    /// whatever path its process took to it). From the process table and
    /// those processes' arguments and open files; the lock itself is never
    /// opened or taken (a look at it can collide with a start: the
    /// assistants page and a starting supervisor both take it). The first
    /// word is enough to know this program: a supervisor whose program file
    /// was replaced or removed by an update still counts. false: no
    /// supervisor lock exists for this installation, or no supervisor holds
    /// it. nil: the lock or the table cannot be looked at, or the arguments
    /// or the open files of a process that could be this installation's
    /// supervisor cannot be read.
    static func supervisorRuns(processes: () -> [(pid: Int32, name: String)]? = ownProcesses,
                               arguments: (Int32) -> [String]? = arguments(of:),
                               programName: (Int32) -> String? = programName(of:),
                               lock: () -> HostStored<HostDir.FileIdentity> = installationLock,
                               holds: (Int32, HostDir.FileIdentity) -> Bool? = holds(_:_:),
                               ownName: String = ownProgramName, me: Int32 = getpid()) -> Bool? {
        let ours: HostDir.FileIdentity
        switch lock() {
        case .absent: return false
        case .notKnown: return nil
        case .value(let identity): ours = identity
        }
        guard let table = processes() else { return nil }
        var unknown = false
        // Only this program's processes are looked at further: by the name
        // the system gave the process when it started this program (it is
        // not changed by a later rename of the file, and can be cut short),
        // or by the program it runs now.
        for process in table where process.pid != me
            && (Self.isNameOf(ownName, process.name) || programName(process.pid) == ownName) {
            let pid = process.pid
            guard let words = arguments(pid) else {
                unknown = true
                continue
            }
            let runsOwn = Self.isNameOf(ownName, process.name)
                || words.first.map { URL(fileURLWithPath: $0).lastPathComponent == ownName } == true || programName(pid) == ownName
            guard isSupervisorInvocation(words, ownName: ownName, runsOwnProgram: runsOwn) else { continue }
            // Another installation's supervisor holds another lock.
            guard let held = holds(pid, ours) else {
                unknown = true
                continue
            }
            if held { return true }
        }
        return unknown ? nil : false
    }

    /// The supervisor lock's file name.
    static let lockName = "supervisor.lock"

    /// Whether the path an open file was found under names the lock: its
    /// last component as given (on Linux a removed file's link reads
    /// "<path> (deleted)", and a file removed is not the installation's
    /// lock; a live file of that longer name is not either).
    static func isLockPath(_ path: String) -> Bool {
        URL(fileURLWithPath: path).lastPathComponent == lockName
    }

    /// This installation's supervisor lock (`<shared root>/supervisor.lock`,
    /// the file the supervisor takes, links followed as it does): absent
    /// when there is none.
    static func installationLock() -> HostStored<HostDir.FileIdentity> {
        var info = stat()
        let path = MachinePaths.sharedRoot().appendingPathComponent(lockName).path
        guard stat(path, &info) == 0 else { return errno == ENOENT ? .absent : .notKnown }
        return .value(HostDir.FileIdentity(info))
    }

    /// Whether the process holds `file` open (by device and inode) under a
    /// path whose last component is the lock's name (`lockName`: another
    /// file of the process that happens to be `file`, such as its log when
    /// a leftover link makes the lock path point there, does not count);
    /// nil when its open files cannot be read here and none of those read
    /// matches. Spawn-free: libproc on macOS, `/proc/<pid>/fd` on Linux.
    static func holds(_ pid: Int32, _ file: HostDir.FileIdentity) -> Bool? {
        #if os(Linux)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/fd") else { return nil }
        var unknown = false
        for name in names {
            let link = "/proc/\(pid)/fd/\(name)"
            var info = stat()
            guard stat(link, &info) == 0 else {
                // (A descriptor closed since the listing is no longer there.)
                if errno != ENOENT { unknown = true }
                continue
            }
            guard HostDir.FileIdentity(info) == file else { continue }
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link) else {
                unknown = true
                continue
            }
            if isLockPath(target) { return true }
        }
        return unknown ? nil : false
        #else
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return nil }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 16)
        let got = entries.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard got > 0 else { return nil }
        var unknown = false
        for entry in entries.prefix(Int(got) / stride) where entry.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, entry.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else {
                unknown = true
                continue
            }
            let vnode = info.pvip.vip_vi.vi_stat
            guard HostDir.FileIdentity(device: UInt64(vnode.vst_dev), inode: UInt64(vnode.vst_ino)) == file else { continue }
            let capacity = MemoryLayout.size(ofValue: info.pvip.vip_path)
            let path = withUnsafePointer(to: &info.pvip.vip_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
            }
            if isLockPath(path) { return true }
        }
        return unknown ? nil : false
        #endif
    }

    /// Whether `name`, the short name the system keeps for a process (cut
    /// to 15 or 16 characters), is `program`'s.
    static func isNameOf(_ program: String, _ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        return name == program || (name.count >= 15 && program.hasPrefix(name))
    }

    /// The live processes of this user (zombies excluded), each with the
    /// short name the system gave it when it started its program; nil when
    /// the table cannot be read. Spawn-free, as `LeftoverChildSweep.snapshot`.
    static func ownProcesses() -> [(pid: Int32, name: String)]? {
        let uid = getuid()
        #if os(Linux)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return nil }
        var out: [(pid: Int32, name: String)] = []
        for name in names {
            guard let pid = Int32(name) else { continue }
            var info = stat()
            guard stat("/proc/\(name)", &info) == 0, info.st_uid == uid,
                  let line = try? String(contentsOfFile: "/proc/\(name)/stat", encoding: .utf8),
                  let open = line.range(of: "("), let close = line.range(of: ")", options: .backwards),
                  open.upperBound <= close.lowerBound else { continue }
            if line[close.upperBound...].split(separator: " ").first == "Z" { continue }
            out.append((pid, String(line[open.upperBound..<close.lowerBound])))
        }
        return out
        #else
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: uid)]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return nil }
        if size == 0 { return [] }
        var buffer = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 16)
        var actual = buffer.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &buffer, &actual, nil, 0) == 0 else { return nil }
        let count = actual / MemoryLayout<kinfo_proc>.stride
        return buffer.prefix(count).filter { Int32($0.kp_proc.p_stat) != SZOMB }.map { proc in
            let name = withUnsafeBytes(of: proc.kp_proc.p_comm) { raw in
                String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            return (proc.kp_proc.p_pid, name)
        }
        #endif
    }

    /// The arguments a process was started with (the program first); nil
    /// when they cannot be read here. Spawn-free: sysctl on macOS (the
    /// process's argument area), procfs on Linux.
    static func arguments(of pid: Int32) -> [String]? {
        #if os(Linux)
        guard let data = FileManager.default.contents(atPath: "/proc/\(pid)/cmdline"), !data.isEmpty else { return nil }
        var words = data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        if words.last == "" { words.removeLast() }
        return words.isEmpty ? nil : words
        #else
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var data = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &data, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let count = Int(data.withUnsafeBytes { $0.load(as: Int32.self) })
        guard count > 0 else { return nil }
        var i = MemoryLayout<Int32>.size
        while i < size && data[i] != 0 { i += 1 }          // the executable's path
        while i < size && data[i] == 0 { i += 1 }          // padding
        var words: [String] = []
        while words.count < count && i < size {
            var j = i
            while j < size && data[j] != 0 { j += 1 }
            words.append(String(decoding: data[i..<j], as: UTF8.self))
            i = j + 1
        }
        return words.count == count ? words : nil
        #endif
    }

    /// The last component of the program a process runs; nil when unknown.
    static func programName(of pid: Int32) -> String? {
        #if os(Linux)
        guard let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe") else { return nil }
        // (A replaced program reads "<path> (deleted)".)
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.hasSuffix(" (deleted)") ? String(name.dropLast(" (deleted)".count)) : name
        #else
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buffer)).lastPathComponent
        #endif
    }

    /// This program's own name (as `programName` reads another's).
    static var ownProgramName: String {
        programName(of: getpid()) ?? URL(fileURLWithPath: CommandLine.arguments.first ?? "briglia").lastPathComponent
    }
}
