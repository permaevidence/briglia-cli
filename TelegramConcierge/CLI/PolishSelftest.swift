import ArgumentParser
import Foundation

/// Phone polish plan v4 §3b and §3c: the daemon's log line and doctor's
/// single-assistant line. Pure functions; touches no state.
struct PolishSelftest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__polish-selftest",
        abstract: "Internal: verify the daemon log line and doctor's single-assistant line.",
        shouldDisplay: false
    )

    func run() async throws {
        guard adaCLIVersion.hasSuffix("-dev") else { throw ValidationError("Needs a development build") }
        var total = 0, failures = 0
        func check(_ name: String, _ value: Bool, _ detail: String = "") {
            total += 1
            if !value { failures += 1 }
            print("\(value ? "✔" : "✖") \(name)\(value || detail.isEmpty ? "" : " — \(detail)")")
        }
        let a = TerminalSession.daemonStatusLine("Listening... (Last check: 10:01:02 AM)")
        let b = TerminalSession.daemonStatusLine("Listening... (Last check: 10:01:03 AM)")
        check("PL1 two polls a second apart give the same daemon line (logged once)", a == b && a == "Listening...", "\(a) | \(b)")
        check("PL2 other statuses are logged as they are",
              TerminalSession.daemonStatusLine("Polling for messages...") == "Polling for messages..."
                  && TerminalSession.daemonStatusLine("Error generating response") == "Error generating response"
                  && TerminalSession.daemonStatusLine("Cancelled (Last check: soon") == "Cancelled (Last check: soon")
        let unleased = UnleasedInstances.Finding(profile: "default", kind: .unleased)
        let lock = UnleasedInstances.Finding(profile: "default", kind: .uncheckable("instance.lock: Permission denied"))
        let single = Doctor.unleasedLine(unleased, registry: .absent)
        check("PL3 doctor, no assistants registry: a running assistant without a lease is an ordinary note, not a problem",
              single == "  · running (one assistant): default", single)
        check("PL4 doctor, a registry present or unreadable: still the coordination problem",
              Doctor.unleasedLine(unleased, registry: .present).hasPrefix("  ✖ running without coordination: default")
                  && Doctor.unleasedLine(unleased, registry: .unreadable("x")).hasPrefix("  ✖ running without coordination"))
        check("PL5 doctor, a lock that cannot be checked is a problem even with no registry",
              Doctor.unleasedLine(lock, registry: .absent).hasPrefix("  ✖ instance lock of default cannot be checked"))
        print("\n\(failures == 0 ? "✔" : "✖") polish selftest: \(total - failures)/\(total) checks passed")
        if failures > 0 { throw ExitCode(1) }
    }
}
