import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Keep the same process, bin directory and search root across transitions.
/// Only the fixed system directories are substituted in automatic mode.
/// The real launcher resolves a test generation whose member records entry
/// and execs the independently hash-checked copy.
final class DiscoveryLauncher {
    let lab = PacksHarness(only: nil)
    let fixtures: DiscoveryFixtures
    let member: String
    let pin: PackPin
    let owner: PacksOwnerSocketServer
    var generation: PackGenRef?
    var state = ""
    var launcher: String { RuntimePaths.binDir.appendingPathComponent("rg").path }

    init(_ fixtures: DiscoveryFixtures) throws {
        self.fixtures = fixtures
        lab.group = fixtures.base
        RuntimePaths.dataRootOverride = fixtures.base
        PackStorePaths.rootOverride = fixtures.url("briglia-packs")
        let quote = PackLaunchers.shQuote
        let log = quote(fixtures.url("trace").path)
        let rg = quote(fixtures.url("pinned-rg").path)
        member = """
        #!/bin/sh
        echo managed >> \(log)
        exec \(rg) "$@"

        """
        pin = lab.scriptPin("ripgrep", cmd: "rg", script: member)
        lab.use([pin])
        let env = try lab.childEnv()
        guard let pins = env["BRIGLIA_PACK_TEST_PINS"], PackSeams.isDev,
              setenv("BRIGLIA_PACK_TEST_PINS", pins, 1) == 0,
              PackPinTable.compiled.digest == lab.table.digest,
              let server = PacksOwnerSocketServer(path: lab.ownerSocketPath, handler: { _ in
                  ["state": "installing", "pack": "ripgrep"]
              }) else { throw PackStoreError("private launcher setup failed") }
        owner = server
        try fixtures.write("system/rg", Data("#!/bin/sh\necho system >> \(log)\nexec \(rg) \"$@\"\n".utf8),
                           executable: true)
    }

    func close() {
        owner.stop()
        unsetenv("BRIGLIA_PACK_TEST_PINS")
        RuntimePaths.dataRootOverride = nil
        PackStorePaths.rootOverride = nil
    }

    func prepare(_ next: String, checks: DiscoveryChecks) throws -> [String] {
        if next != state {
            state = next
            if fixtures.fm.fileExists(atPath: launcher) { try fixtures.fm.removeItem(atPath: launcher) }
            switch next {
            case "absent", "system":
                break
            case "stale":
                _ = try lab.launcher("ripgrep", "rg", pins: String(repeating: "e", count: 64))
                let probe = try lab.runTool(launcher)
                checks.check(probe.status == 69 && lab.report(probe.err)?.cause == .release_mismatch,
                             "stale launcher control")
            case "missing-pack":
                _ = try lab.launcher("ripgrep", "rg")
            case "installing", "unavailable":
                // Simulate a race after a successful readiness check.
                if generation == nil { generation = try lab.installScript(pin, cmd: "rg", script: member) }
                let status = next == "installing" ? 75 : 69
                let message = status == 75
                    ? #"{"briglia_pack_status":{"state":"installing","pack":"ripgrep"}}"#
                    : #"{"briglia_pack_failure":{"pack":"ripgrep","step":"refused"}}"#
                let script = "#!/bin/sh\n\(PackLaunchers.launcherHeader)\necho '\(message)' >&2\nexit \(status)\n"
                try fixtures.write("bin/rg", Data(script.utf8), executable: true)
            case "launch":
                try fixtures.write("bin/rg", Data("#!\(fixtures.url("missing").path)\n".utf8), executable: true)
            case "ready", "preferred", "replaced":
                if next != "preferred" { generation = try lab.installScript(pin, cmd: "rg", script: member) }
                _ = try lab.launcher("ripgrep", "rg")
                let probe = try lab.runTool(launcher, ["--version"])
                checks.check(probe.status == 0 && probe.out.contains("ripgrep 16.0.0"), "launcher readiness control")
            case "damaged":
                guard let generation else { throw PackStoreError("expected ready generation") }
                let file = PackStorePaths.genDir(generation.pin, generation.generation).appendingPathComponent("bin/rg")
                guard chmod(file.deletingLastPathComponent().path, 0o755) == 0, chmod(file.path, 0o755) == 0 else {
                    throw PackStoreError("could not prepare damaged generation")
                }
                try Data((member + "# wrong size\n").utf8).write(to: file)
                _ = try lab.launcher("ripgrep", "rg")
                let probe = try lab.runTool(launcher, ["--version"])
                checks.check(probe.status == 69 && probe.out.isEmpty, "damaged launcher refusal control")
            default:
                throw PackStoreError("unknown launcher state")
            }
        }
        try fixtures.text("trace", "")
        return ["system", "preferred"].contains(next) ? [fixtures.url("system").path] : []
    }

    func verify(_ processes: [Process], attempts: [String], checks: DiscoveryChecks) throws {
        let path = fixtures.url("system/rg").path
        let executables = processes.compactMap { $0.executableURL?.path }
        let trace = try String(contentsOf: fixtures.url("trace"), encoding: .utf8).split(separator: "\n")
        let ready = ["ready", "preferred", "replaced"].contains(state)
        let expected = ready ? "managed" : state == "system" ? "system" : ""
        checks.check(trace.map { String($0) } == (expected.isEmpty ? [] : [expected]), "expected execution '\(expected)'")
        checks.check(attempts.allSatisfy { $0 == launcher || $0 == path }, "shell lookup or direct pack bypass")
        if state == "launch" {
            checks.check(attempts.contains(launcher) && !executables.contains(launcher), "missing launch failure")
        }
        if ready { checks.check(executables.contains(launcher), "automatic selection missed managed launcher") }
        if ["installing", "unavailable"].contains(state) {
            let status: Int32 = state == "installing" ? 75 : 69
            checks.check(processes.contains { $0.executableURL?.path == launcher && !$0.isRunning && $0.terminationStatus == status },
                         "expected launcher exit \(status)")
        }
        if state == "system" { checks.check(executables.contains(path), "system fallback") }
        checks.check(owner.types("pack_request") == 0, "selection requested an install")
    }

    func verifyComplexInclude(executor: ToolExecutor, checks: DiscoveryChecks) async throws {
        checks.current = "automatic/managed-include"
        try fixtures.text("managed/.ignore", "skip.txt\n")
        try fixtures.text("managed/sub/a.txt", "HIT one\n")
        try fixtures.text("managed/sub/b.txt", "before\nHIT two\n")
        try fixtures.text("managed/sub/skip.txt", "HIT ignored\n")
        try fixtures.text("managed/sub/data.txt", "HIT binary\0\n")
        let spec = """
        {"id":"managed-include","tool":"grep",
         "args":{"path":"managed","pattern":"HIT","include":"sub/*.txt"},
         "expect":{"backend":"ripgrep","complete":true,"total":2,"lines":[
           {"file":"sub/a.txt","line":1,"text":"HIT one"},
           {"file":"sub/b.txt","line":2,"text":"HIT two"}]}}
        """
        let row = try JSONDecoder().decode(DiscoveryCase.self, from: Data(spec.utf8))
        let call = try row.call(in: fixtures)
        let deps = DiscoveryTestDependencies(fixtures: fixtures, fault: "preferred")
        deps.systemDirectories = try prepare("preferred", checks: checks)
        let content = await DiscoveryTools.$testing.withValue(deps) { await executor.executeGrep(call) }
        let wire = try ProviderToolResultRenderer.wireText(for: ToolResultMessage(toolCallId: call.id, content: content))
        try checks.verify(wire, row: row, engine: "automatic", path: row.path(in: fixtures))
        let children = deps.processes
        let trace = try String(contentsOf: fixtures.url("trace"), encoding: .utf8)
        checks.check(trace == "managed\nmanaged\nmanaged\n" && deps.attempts == Array(repeating: launcher, count: 3) &&
                     children.count == 3 && children.allSatisfy { deps.launched($0, executable: launcher) && !$0.isRunning } &&
                     children.first?.arguments?.contains("--files") == true &&
                     children.dropFirst().allSatisfy { $0.arguments?.last == "-" }, "expected managed walk and two inputs")
        checks.check(!deps.usedNative && owner.types("pack_request") == 0, "unexpected fallback or install request")
    }
}
