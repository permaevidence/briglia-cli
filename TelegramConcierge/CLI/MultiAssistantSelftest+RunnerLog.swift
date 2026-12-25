import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The runner's log is outside the folders of the assistants, so neither a
/// wipe nor a deletion reaches it: nothing a person said may be in there.
extension ProfileHarness {
    func runnerLogChecks() throws {
        let fm = FileManager.default
        let paths = AssistantRegistry.Paths(root: root.appendingPathComponent("runner-log"))
        let log = AssistantControl.supervisorLogURL(paths)
        func text() -> String { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }
        AssistantControl.tidySupervisorLog(paths)
        check("runner log: cleaning creates nothing", !fm.fileExists(atPath: paths.root.path))

        try PrivateStorage.ensureDirectory(paths.root)
        let own = ["[Work] · started (pid 12)", "Fatal error: Index out of range", "[Work] · exited (status 5); restarting in 1 s"]
        let repeated = ["[Work] [ConversationManager] Transcribed voice: violet harbour", "[Work] and its second line",
                        "[Sofia’s [new] one] [FileDescriptionService] Saved description: crimson orchard"]
        try Data(([own[0]] + repeated + own.dropFirst()).map { $0 + "\n" }.joined().utf8).write(to: log)
        // As the runner has it open.
        let writer = open(log.path, O_WRONLY | O_APPEND | O_CLOEXEC)
        guard writer >= 0 else { throw ExtrasRunner.Failure.unavailable }
        defer { close(writer) }
        func say(_ line: String) { _ = Array((line + "\n").utf8).withUnsafeBytes { write(writer, $0.baseAddress, $0.count) } }
        AssistantControl.tidySupervisorLog(paths)
        say("[Work] · stopped")
        check("runner log: the words of the assistants go, what the runner said and the reason of a crash stay",
              text() == (own + ["[Work] · stopped"]).map { $0 + "\n" }.joined(), text())

        var settings = Supervisor.Settings()
        settings.registryPaths = paths
        settings.extrasOnly = true
        settings.output = say
        let runner = Supervisor(settings: settings)
        let rest = String(repeating: "x", count: 1100)
        for number in 1...1200 { runner.settings.output("\(number) \(rest)") }
        let size = text().utf8.count
        check("runner log: it doesn't grow for ever, and the newest lines stay",
              size > 200 << 10 && size < 1 << 20 && text().hasSuffix("1199 \(rest)\n1200 \(rest)\n"), "\(size)")

        let other = root.appendingPathComponent("not-the-runner-log")
        try Data("[Work] keep\n".utf8).write(to: other)
        try fm.removeItem(at: log)
        try fm.createSymbolicLink(at: log, withDestinationURL: other)
        AssistantControl.tidySupervisorLog(paths)
        check("runner log: a link to another file is left alone", (try? String(contentsOf: other, encoding: .utf8)) == "[Work] keep\n")
    }

    /// The same with real programs. In `lab` the first assistant runs, and
    /// Work and Crashy are on without a runner.
    func runnerLogProcesses(_ lab: ProfileHarness, seams: [String: String], first: MAChild) throws {
        typealias Runner = ExtrasRunner
        let fm = FileManager.default, paths = lab.regPaths, log = AssistantControl.supervisorLogURL(paths)
        let old = "amber lantern", new = "violet harbour", kept = "[Work] · exited (status 5); restarting in 1 s\n"
        func live(_ name: String) -> Int { lab.liveAssistants(lab.extraLeaseDir(name)).count }
        func own(_ name: String) -> String { lab.dataBase + "/briglia-profiles/\(name)/logs/daemon.log" }
        func holds(_ path: String, _ words: String) -> Bool { fm.contents(atPath: path)?.range(of: Data(words.utf8)) != nil }
        func fromBefore() throws { try Data("[Work] [ConversationManager] Transcribed voice: \(old)\n\(kept)".utf8).write(to: log) }
        func cleaned() -> Bool { fm.contents(atPath: log.path) == Data(kept.utf8) }

        try fromBefore()
        var environment = seams
        environment[Runner.launchKey] = "independent"
        guard let runner = lab.startChild(["daemon", "--all", "--extras-only"], extraEnv: environment) else {
            throw Runner.Failure.unavailable
        }
        defer { if runner.running { runner.kill() } }
        let names = ["work", "crashy"]
        guard until(40, { names.allSatisfy { live($0) == 1 && fm.fileExists(atPath: own($0)) } }) else { throw Runner.Failure.incomplete }
        for name in names {
            let file = try FileHandle(forWritingTo: URL(fileURLWithPath: own(name)))
            _ = try file.seekToEnd()
            try file.write(contentsOf: Data("[ConversationManager] Transcribed voice: \(new)\n".utf8))
            try file.close()
        }
        Thread.sleep(forTimeInterval: 2)
        let told = names.allSatisfy { holds(own($0), new) }
        Runner.Leave.ask(now: false, paths: paths)
        check("runner log: the runner says what it does, and repeats nothing that an assistant prints",
              runner.waitExit(40) == 0 && told && cleaned() && runner.output.contains("[Work] · started")
                && !runner.output.contains(new), String(runner.output.suffix(600)))

        first.kill()
        let removed = lab.run(["profiles", "remove", "work", "--yes", "--no-export"])
        let wiped = lab.sharedProbe("crashy", "wipe-logs")
        let logs = lab.files(under: lab.home).filter { $0.contains(".log") || $0.contains("/logs/") }
        let left = (lab.files(under: lab.sharedDir) + logs).filter { holds($0, new) || holds($0, old) }
        check("runner log: after a deletion and a wipe the words are in no log and in no shared file",
              removed.status == 0 && wiped["failures"] as? [String] == [] && left.isEmpty, "\(left) \(wiped) \(removed.out)")

        for name in lab.registryDoc()?.records.map(\.name) ?? [] where name != AssistantProfile.defaultName {
            try AssistantControl.setAutostart(name, false, registryPaths: paths)
        }
        try fromBefore()
        guard let again = lab.startChild(["daemon"], extraEnv: seams) else { throw Runner.Failure.unavailable }
        defer { again.kill() }
        check("runner log: the first assistant cleans it when it starts, also when all the others are off",
              until(40, cleaned) && again.running && !AssistantControl.supervisorRunning(paths), String(again.output.suffix(600)))
    }
}
