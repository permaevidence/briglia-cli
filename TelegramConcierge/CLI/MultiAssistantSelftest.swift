import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Hidden selftest of multi-assistant stage 2 (MULTI_ASSISTANT_PLAN §4.3,
/// §4.4, §5.6, §5.7, §6, §25): member leases and the entry protocol,
/// identity transactions, profile removal and stop, the upgrade barrier and
/// its recovery, the supervisor, the shared ChatGPT login. Same isolation as
/// `__profile-isolation-selftest` (ProfileHarness): scratch XDG roots, a
/// hard link named `briglia-mw-profiles`, throwaway preference domains.
struct MultiAssistantSelftest: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__multi-assistant-selftest",
        abstract: "Internal: multi-assistant stage-2 selftest.",
        shouldDisplay: false
    )

    @Option(name: .customLong("only")) var only: String?

    func run() throws {
        let h = try ProfileHarness(only: only)
        if h.only == "ordinary-shared-read", h.section("ordinary-shared-read") {
            defer { try? FileManager.default.removeItem(at: h.root) }
            try h.ordinarySharedReadSection()
            print("\n\(h.total - h.failures)/\(h.total) multi-assistant checks passed")
            if h.failures > 0 { throw ExitCode(1) }
            return
        }
        if h.only == "ordinary-host-read", h.section("ordinary-host-read") {
            defer { try? FileManager.default.removeItem(at: h.root) }
            try h.ordinaryHostReadSection()
            print("\n\(h.total - h.failures)/\(h.total) multi-assistant checks passed")
            if h.failures > 0 { throw ExitCode(1) }
            return
        }
        if h.only == "ordinary-status-read", h.section("ordinary-status-read") {
            // This direct fixture creates no children or preference domains.
            defer { try? FileManager.default.removeItem(at: h.root) }
            try h.ordinaryStatusReadSection()
            print("\n\(h.total - h.failures)/\(h.total) multi-assistant checks passed")
            if h.failures > 0 { throw ExitCode(1) }
            return
        }
        defer { h.cleanup() }
        // Run before cleanup (defers unwind in reverse): first no test daemon
        // may outlive the harness, then every extra's preference domain goes.
        defer { h.purgeProfileDomains() }
        defer { h.reapLeasedProcesses() }
        if h.section("leases") { h.leasesSection() }
        if h.section("identity") { h.identitySection() }
        if h.section("remove") { h.removeSection() }
        if h.section("upgrade") { h.upgradeSection() }
        if h.section("supervisor") { h.supervisorSection() }
        if h.section("chatgpt") { h.sharedLoginSection() }
        if h.section("round2") { h.stage2Round2Section() }
        if h.section("round3") { h.stage2Round3Section() }
        if h.section("stage3") { h.stage3Section() }
        if h.section("stage3e2e") { h.stage3ProcessSection() }
        if h.section("restartargv") { h.restartArgvSection() }
        if h.section("siwc") { h.siwcSection() }
        if h.section("setupwipe") { h.setupWipeSection() }
        if h.section("services") {
            let services = try ProfileHarness(only: "services")
            defer { services.cleanup() }
            defer { services.purgeProfileDomains() }
            do { try services.servicesSection() }
            catch { services.check("service fixture completed", false) }
            h.total += services.total
            h.failures += services.failures
        }
        if h.section("accounts") {
            for part in 0..<3 {
                let accounts = try ProfileHarness(only: "accounts")
                defer { accounts.cleanup() }
                defer { accounts.purgeProfileDomains() }
                do {
                    switch part {
                    case 0: try accounts.freshProviderAccountsSection()
                    case 1: try accounts.providerAccountsSection()
                    default: try accounts.serverAddressSection()
                    }
                } catch { accounts.check("account fixture completed", false) }
                h.total += accounts.total
                h.failures += accounts.failures
            }
        }
        if h.only == nil || h.only == "supervisor" { h.extrasRunnerSection() }
        if h.only == nil || h.only == "supervisor" { h.extrasAPISection() }
        if h.only == nil || h.only == "supervisor" { h.runnerHandoverSection() }
        if h.only == nil || h.only == "supervisor" { h.commandsSection() }
        if h.section("ordinary-runner") { h.ordinaryRunnerSection() }
        if h.only == "ordinary-worker-locks", h.section("ordinary-worker-locks") { h.ordinaryWorkerLocksSection() }
        if h.only == "assistants-upgrade-restart", h.section("assistants-upgrade-restart") { h.assistantsUpgradeRestartSection() }
        print("\n\(h.total - h.failures)/\(h.total) multi-assistant checks passed")
        if h.failures > 0 { throw ExitCode(1) }
    }
}

/// Hidden test probe: reports this process's member lease and can hold it,
/// or hold an offline identity transaction, for the race tests.
struct MemberProbeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__member-probe",
        abstract: "Internal: member-lease probe for selftests.",
        shouldDisplay: false
    )

    @Flag(name: .customLong("assistant")) var assistant = false
    @Option(name: .customLong("hold")) var hold: Double = 0
    @Option(name: .customLong("hold-tx")) var holdTx: String?
    @Flag(name: .customLong("long-lived")) var longLived = false
    @Flag(name: .customLong("promote")) var promote = false
    @Option(name: .customLong("reexec-after")) var reexecAfter: Double?
    /// RestartArgv: print the restart argv (before and after --promote).
    @Flag(name: .customLong("print-restart-argv")) var printRestartArgv = false
    /// Run the real restart path with the dev intercept: prints the argv it
    /// would exec, then exits 0.
    @Flag(name: .customLong("restart-now")) var restartNow = false

    func run() throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        if longLived { MemberEntry.startSessionBarrierWatch(poll: 0.5) }
        var info: [String: Any] = ["profile": AssistantProfile.selectedName, "pid": Int(getpid())]
        if let lease = MemberEntry.current {
            info["uuid"] = lease.uuid
            info["role"] = lease.sidecar.role
            info["directory"] = lease.directory.path
        }
        if let g = MemberEntry.generation { info["generation"] = g }
        if let r = MemberEntry.reexecBarrierId { info["reexecBarrier"] = r }
        let data = try JSONSerialization.data(withJSONObject: info, options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        func argvJSON(_ a: [String]) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: a)) ?? Data(), as: UTF8.self)
        }
        if printRestartArgv { print("RESTART_ARGV_BEFORE:" + argvJSON(RestartArgv.current)) }
        if promote, let lease = MemberEntry.current {
            let refusal = MemberEntry.promoteToAssistant(kind: "chat")
            let onDisk = MemberLeases.readSidecar(lease.sidecarURL)
            print("PROMOTED:\(refusal ?? "ok"):\(onDisk?.role ?? "?"):\(onDisk?.sessionKind ?? "?"):\(lease.uuid)")
        } else if promote {
            // Single assistant, no coordination: no member lease, same call.
            print("PROMOTED-UNLEASED:\(MemberEntry.promoteToAssistant(kind: "chat") ?? "ok")")
        }
        if printRestartArgv { print("RESTART_ARGV_AFTER:" + argvJSON(RestartArgv.current)) }
        if restartNow {
            // restartNow is @MainActor; this command runs off the main thread
            // (async main services the main queue meanwhile).
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    UpgradeService.restartInterceptForTesting = {
                        print("RESTART_EXEC:" + argvJSON(UpgradeService.restartArgumentsForTesting ?? []))
                    }
                    UpgradeService.restartNow()
                }
            }
            Thread.sleep(forTimeInterval: 30)
            print("RESTART_NOT_REACHED")
        }
        var ticket: IdentityChange.Ticket?
        if let holdTx {
            let parts = holdTx.split(separator: ":", maxSplits: 1).map(String.init)
            let kind: AssistantRegistry.Kind = parts.first == "inbox" ? .inbox : .bot
            do {
                ticket = try IdentityChange.begin(kind: kind, rawValue: parts.count > 1 ? parts[1] : "", mode: .offline)
                print("TX_HELD")
            } catch {
                print("TX_REFUSED:\(error)")
            }
        }
        if let reexecAfter {
            // R3: the running image's sequence is compared with a validated
            // installed release that appeared after this process started.
            Thread.sleep(forTimeInterval: reexecAfter)
            UpgradeBarrier.reexecIfOlder()
            print("CONTINUED-ON-OLD-IMAGE")
        }
        if hold > 0 { Thread.sleep(forTimeInterval: hold) }
        ticket?.finish()
        print("PROBE_DONE")
    }
}
