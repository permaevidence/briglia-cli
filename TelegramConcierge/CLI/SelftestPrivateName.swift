import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Selftests that do not isolate their own preferences domain must never
/// run as `briglia`: on macOS the process name picks the preferences domain,
/// and `briglia` is the live install's (`~/Library/Preferences/briglia.plist`).
/// Run as `briglia`, such a selftest re-runs itself through a hard link with
/// a private `briglia-mw-…` name beside the binary (so resource bundles still
/// resolve), with the same arguments and environment, purges that private
/// domain afterwards and exits with the child's status. If the link cannot be
/// made, it refuses (exit 2) instead of running under the live name.
enum SelftestPrivateName {
    static func ensure(_ suite: String) {
        let argv0 = URL(fileURLWithPath: CommandLine.arguments[0])
        guard argv0.lastPathComponent == "briglia" || ProcessInfo.processInfo.processName == "briglia" else { return }
        let me = (Bundle.main.executableURL ?? argv0).resolvingSymlinksInPath()
        let name = "briglia-mw-\(suite)-\(getpid())"
        let linked = me.deletingLastPathComponent().appendingPathComponent(name)
        unlink(linked.path)
        guard link(me.path, linked.path) == 0 else {
            print("✖ refusing to run \(suite) as `briglia` (the live preferences domain); could not create the private name \(name): \(String(cString: strerror(errno)))")
            exit(2)
        }
        let p = Process()
        p.executableURL = linked
        p.arguments = Array(CommandLine.arguments.dropFirst())
        p.environment = ProcessInfo.processInfo.environment
        var status: Int32 = 1
        do {
            try p.run()
            p.waitUntilExit()
            status = p.terminationReason == .exit ? p.terminationStatus : 128 + p.terminationStatus
        } catch {
            print("✖ could not start \(suite) under the private name \(name): \(error)")
            status = 2
        }
        unlink(linked.path)
        TestPrefsDomains.purge(name)
        exit(status)
    }
}
