import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Updating and restarting while several assistants work: our own runner of
/// the extras across an update and a crash, the Mac app's runner across an
/// update, assistants that are off, and the registry of 0.2.86 in both
/// directions. The barrier itself, with every interruption, is in `upgrade`
/// and `stage3e2e`.
extension ProfileHarness {
    func assistantsUpgradeRestartSection() {
        do {
            try crashedRunnerChecks()
            try olderRegistryChecks()
        } catch { check("assistants upgrade: records", false, "\(error)") }
        func processes(_ name: String, _ run: (ProfileHarness) throws -> Void) {
            do {
                let lab = try ProfileHarness(only: nil)
                defer {
                    lab.reapLeasedProcesses()
                    lab.purgeProfileDomains()
                    lab.cleanup()
                }
                try run(lab)
            } catch { check("assistants upgrade: \(name)", false, "\(error)") }
        }
        processes("our own runner", runnerAcrossUpdate)
        #if os(macOS)
        processes("the Mac app's runner", appRunnerAcrossUpdate)
        #endif
    }

    private func crashedRunnerChecks() throws {
        let paths = AssistantRegistry.Paths(root: root.appendingPathComponent("crashed-runner"))
        try PrivateStorage.ensureDirectory(paths.root)
        let main = AssistantRegistry.newRecord(name: "default", displayName: "Main")
        let work = AssistantRegistry.newRecord(name: "work", displayName: "Work")
        try AssistantRegistry.write(.init(version: 1, records: [main, work]), paths)
        let dir = try ExtrasRunner.directory(paths)
        func boot(_ image: Int, host: Bool = false) -> Bool {
            ExtrasBoot.needed(paths: paths, isDefault: true, owner: .terminalDaemon, hostPresent: host,
                              image: image, service: { _ in false })
        }
        func left(_ scope: String, _ change: (inout ExtrasRunner.Slot) -> Void = { _ in }) throws -> Bool {
            let ticket = ExtrasRunner.Ticket(scope: scope, runner: HostContext.newInstanceID(), mainGeneration: main.generation,
                                             profile: work.name, generation: work.generation, id: HostContext.newInstanceID())
            var slot = ExtrasRunner.Slot(ticket: ticket)
            change(&slot)
            try ExtrasRunner.edit(dir, initialize: true) { $0[work.name] = slot }
            return boot(2)
        }
        let own = ExtrasRunner.ownScope(main.generation)
        check("AUR01 without a trace of a runner, only a new start of the first assistant starts the others", boot(1) && !boot(2))
        let crashed = try left(own)
        check("AUR02 a runner that crashed is started again, also after an update or /restart, never beside the Mac app",
              crashed && !boot(2, host: true))
        let ended = try left(own) { $0.cleanExit = true }
        let stopping = try left(own) { $0.stopAuthorization = "stop" }
        let foreign = try left("another-owner")
        check("AUR03 assistants that ended or were being stopped, and those of another owner, start no runner",
              !ended && !stopping && !foreign)
    }

    /// The registry as 0.2.86 reads and writes it.
    private struct Older: Codable, Equatable {
        struct Record: Codable, Equatable {
            var name: String
            var generation: String
            var state: String
            var removingOp: String?
            var addingOp: String?
            var autostart: Bool
            var displayName: String
            var activeTx: [String: AssistantRegistry.ActiveTx]
            var bot: AssistantRegistry.Slot
            var inbox: AssistantRegistry.Slot
            var startRevision: Int?
        }
        var version: Int
        var records: [Record]
    }

    private func olderRegistryChecks() throws {
        let paths = AssistantRegistry.Paths(root: root.appendingPathComponent("older-registry"))
        try PrivateStorage.ensureDirectory(paths.root)
        func record(_ name: String, _ display: String, bot: String, on: Bool, revision: Int?) -> Older.Record {
            .init(name: name, generation: UUID().uuidString.lowercased(), state: "active", autostart: on, displayName: display,
                  activeTx: [:], bot: .init(current: AssistantRegistry.digest(.bot, bot)),
                  inbox: .init(current: AssistantRegistry.digest(.inbox, "\(name)@example.com")), startRevision: revision)
        }
        let older = Older(version: 1, records: [record("default", "Bree", bot: "1001:x", on: true, revision: nil),
                                                record("work", "Lavoro è", bot: "1002:x", on: false, revision: 3),
                                                record("home", "Casa", bot: "1003:x", on: true, revision: 1)])
        func write() throws { try PrivateStorage.writeAtomically(try JSONEncoder().encode(older), to: paths.registry, mode: 0o600) }
        func stored() throws -> Older { try JSONDecoder().decode(Older.self, from: Data(contentsOf: paths.registry)) }
        let directory = MachineDirectory(paths: paths, readName: { "Bree" }, readMain: { .absent })
        try write()
        let first = try directory.prepare()
        check("AUR04 the first start after 0.2.86 keeps every name, bot, inbox, identity and switch",
              try stored() == older && first.members.map(\.id) == ["default", "work", "home"]
                && first.members.map(\.name) == ["Bree", "Lavoro è", "Casa"] && Set(first.members.map(\.character)).count == 3)
        check("AUR05 a list that is new to every phone begins at 1", try first.revision == 1 && directory.prepare() == first)
        // Back on 0.2.86, which reads the file and writes it without the
        // new fields, and then on this version again.
        try write()
        let returned = try directory.prepare()
        check("AUR06 after 0.2.86 wrote the registry the list goes on above every revision a phone has seen",
              try returned.revision > 1_700_000_000 && returned.members.map(\.generation) == first.members.map(\.generation)
                && stored() == older && directory.prepare() == returned)
    }

    private struct Setup: Error { let what: String }

    /// An installation with an update ready: Work and Up on, Solo switched off.
    private func installation(_ lab: ProfileHarness) throws -> UpgradeFixture {
        guard let fx = lab.makeUpgradeFixture() else { throw Setup(what: "installation") }
        try lab.writeDefaultSecrets(["llm_provider": "openai_compatible", "openai_compatible_base_url": "http://127.0.0.1:9/v1",
                                     "openai_compatible_model": "mock-model", "openai_compatible_api_key": "k",
                                     "assistant_name": "Bree", "user_name": "Test"])
        guard lab.ensureExtra("work", display: "Work"), lab.ensureExtra("up", display: "Up"),
              lab.ensureExtra("solo", display: "Solo") else { throw Setup(what: "assistants") }
        try AssistantControl.setAutostart("solo", false, registryPaths: lab.regPaths)
        return fx
    }

    private func runnerAcrossUpdate(_ lab: ProfileHarness) throws {
        let fx = try installation(lab)
        let paths = lab.regPaths
        func leases(_ name: String) -> [MemberLeases.Entry] {
            lab.liveAssistants(name == "default" ? lab.defaultMembers : lab.extraLeaseDir(name))
        }
        func pid(_ name: String) -> Int32? { leases(name).first?.sidecar?.pid }
        func boot(_ image: Int) -> Bool {
            ExtrasBoot.needed(paths: paths, isDefault: true, owner: .terminalDaemon, hostPresent: false,
                              image: image, service: { _ in false })
        }
        let stop = lab.root.appendingPathComponent("runner-stop")
        func startRunner() throws -> MAChild {
            guard let child = lab.startFrom(fx, ["daemon", "--all", "--extras-only"], extra: [
                ExtrasRunner.launchKey: "independent", "BRIGLIA_TEST_SUPERVISOR_BACKOFF": "0.1",
                "BRIGLIA_TEST_SUPERVISOR_STOP_FILE": stop.path]) else { throw Setup(what: "runner") }
            return child
        }
        guard let first = lab.startFrom(fx, ["daemon"]) else { throw Setup(what: "first assistant") }
        defer { first.kill(SIGTERM) }
        var runner = try startRunner()
        defer {
            try? Data().write(to: stop)
            _ = until(40) { !AssistantControl.supervisorRunning(paths) }
            runner.kill()
        }
        let upLog = lab.dataBase + "/briglia-profiles/up/logs/daemon.log"
        let ready = first.waitFor(60) { $0.contains("daemon running") }
            && until(60) { leases("default").count == 1 && leases("work").count == 1 && leases("up").count == 1 }
            // Before this line a SIGTERM ends it like a crash, and it is started again.
            && until(60) { (try? String(contentsOfFile: upLog, encoding: .utf8))?.contains("Briglia daemon running") == true }
        guard ready else { throw Setup(what: "start: \(first.output.suffix(400)) \(runner.output.suffix(400))") }

        // It ends by itself, still switched on.
        let ended = pid("up").map { kill($0, SIGTERM) == 0 } == true
        check("AUR07 an assistant stopped by itself stays off under the runner",
              ended && until(20) { runner.output.contains("[Up] · stopped") } && leases("up").isEmpty)

        let before = (pid("default"), pid("work"))
        let update = lab.runFrom(fx, ["upgrade", "--yes"])
        let renewed = until(60) { ["default", "work"].allSatisfy { leases($0).first?.sidecar?.releaseSequence == 124 } }
        check("AUR08 every assistant that was on goes on as the new version, in place and once",
              update.status == 0 && renewed && before.0 != nil && before.1 != nil && pid("default") == before.0 && pid("work") == before.1
                && leases("default").count == 1 && leases("work").count == 1, update.out)
        let followed = until(60) { runner.output.components(separatedBy: "Briglia is running the other assistants.").count == 3 }
        check("AUR09 the runner follows the update in its own process", followed && runner.running, String(runner.output.suffix(600)))
        Thread.sleep(forTimeInterval: 2)
        check("AUR10 the runner's change starts nobody: on stays on, stopped and switched off stay off",
              pid("work") == before.1 && leases("work").count == 1 && leases("up").isEmpty && leases("solo").isEmpty)

        if let old = pid("work") { _ = kill(old, SIGKILL) }
        check("AUR11 an assistant that crashes after the update is started again, once",
              until(40) { leases("work").count == 1 && pid("work") != before.1 } && runner.running, String(runner.output.suffix(600)))
        try AssistantControl.setAutostart("up", true, registryPaths: paths)
        check("AUR12 Start still starts the one that was stopped before the update", until(40) { leases("up").count == 1 })

        // The runner crashes. Its assistants go on; the first assistant sees
        // that it is missing, although it was only restarted in place.
        let working = (pid("work"), pid("up"))
        runner.kill()
        check("AUR13 a crash of the runner stops no assistant and is noticed",
              working.0 != nil && pid("work") == working.0 && pid("up") == working.1 && boot(2))
        runner = try startRunner()
        let back = until(20) { AssistantControl.supervisorRunning(paths) }
        Thread.sleep(forTimeInterval: 2)
        check("AUR14 the next runner takes them over instead of starting them twice",
              back && runner.running && pid("work") == working.0 && pid("up") == working.1
                && leases("work").count == 1 && leases("up").count == 1)
        try Data().write(to: stop)
        check("AUR15 a runner that is stopped ends its assistants, leaves the first one alone and is not started again",
              until(60) { !AssistantControl.supervisorRunning(paths) } && leases("work").isEmpty && leases("up").isEmpty
                && first.running && pid("default") == before.0 && !boot(2))
    }

    #if os(macOS)
    /// Started with the capability and the choice of the Mac app. Its
    /// instance and rows are all the app knows of a runner.
    private func appRunnerAcrossUpdate(_ lab: ProfileHarness) throws {
        let fx = try installation(lab)
        guard lab.ensureExtra("former", display: "Former"), lab.ensureExtra("spare", display: "Spare")
        else { throw Setup(what: "former") }
        // A real update records the version its program says of itself. The
        // app's runner starts nobody from a program that says another one.
        try adaCLIVersion.write(to: fx.staged.appendingPathComponent("version"), atomically: true, encoding: .utf8)
        let paths = lab.regPaths
        try AssistantControl.setAutostart("spare", false, registryPaths: paths)
        let base = UpgradeIntentStore(root: lab.defaultMembers.deletingLastPathComponent().deletingLastPathComponent())
        let host = base.root.appendingPathComponent("host", isDirectory: true)
        try PrivateStorage.ensureDirectory(host)
        try PrivateStorage.writeAtomically(Data(), to: host.appendingPathComponent("intent.lock"), mode: 0o600)
        func choose(_ desired: String, _ counter: Int) throws {
            let record = HostIntent.Record(desired: desired, counter: counter, writer: "starter", at: counter)
            try PrivateStorage.writeAtomically(try JSONEncoder().encode(record),
                                               to: host.appendingPathComponent("intent.json"), mode: 0o600)
        }
        func command(_ action: ExtrasAPI.Action, _ counter: Int) -> ExtrasRunner.Command {
            .init(action: action, id: HostContext.newInstanceID(), counter: counter, profile: nil, generation: nil)
        }
        try choose(HostIntent.running, 1)
        guard let main = lab.generation("default") else { throw Setup(what: "registry") }
        var launch = ExtrasRunner.Launch(owner: HostContext.newInstanceID(), mainGeneration: main, drainOnly: false)
        launch.binding = try ExtrasRunner.Binding.capture(generation: main, counter: 1, base: base, paths: paths)
        launch.origin = HostContext.newInstanceID()
        func startRunner() throws -> MAChild {
            guard let child = lab.startFrom(fx, ["daemon", "--all", "--extras-only"], extra: [
                ExtrasRunner.launchKey: String(decoding: try JSONEncoder().encode(launch), as: UTF8.self)])
            else { throw Setup(what: "runner") }
            return child
        }
        let runner = try startRunner()
        defer { runner.kill() }
        func status() -> ExtrasRunner.Status? { try? ExtrasRunner.status(launch, paths: paths) }
        func shows(_ name: String, _ state: ExtrasRunner.State) -> Bool {
            status()?.children.contains { $0.profile == name && $0.state == state } == true
        }
        func work() -> [MemberLeases.Entry] { lab.liveAssistants(lab.extraLeaseDir("work")) }
        let dir = try ExtrasRunner.directory(paths)
        /// Its entry stays with the runner. Without it the rest shows nothing.
        func deleteInTerminal(_ name: String) throws {
            let deleted = lab.runFrom(fx, ["profiles", "remove", name, "--yes", "--no-export"])
            guard deleted.status == 0, until(10, { (try? ExtrasRunner.workers(in: dir))?[name]?.worker?.gone == true })
            else { throw Setup(what: "delete: \(deleted.out)") }
        }
        guard until(60, { shows("work", .running) && shows("up", .running) && shows("former", .running) }) else {
            throw Setup(what: "start: \(runner.output.suffix(600))")
        }
        // The runner has to follow the update although one was deleted.
        try deleteInTerminal("former")
        guard let up = lab.liveAssistants(lab.extraLeaseDir("up")).first?.sidecar?.pid, kill(up, SIGTERM) == 0,
              until(20, { shows("up", .stopped) }), let before = status(),
              let pid = work().first?.sidecar?.pid else { throw Setup(what: "stop") }

        let update = lab.runFrom(fx, ["upgrade", "--yes"])
        let followed = until(60) { runner.output.components(separatedBy: "Briglia is running the other assistants.").count == 3 }
        check("AUR16 the Mac app's runner follows the update in its own process, after its assistants",
              update.status == 0 && followed && runner.running && work().first?.sidecar?.releaseSequence == 124,
              update.out + String(runner.output.suffix(600)))
        let same = until(20) { status() == before }
        check("AUR17 for the app it is the same runner with the same assistants, and the stopped one stays stopped",
              same && work().count == 1 && work().first?.sidecar?.pid == pid
                && lab.liveAssistants(lab.extraLeaseDir("up")).isEmpty, String(describing: status()))
        let again = try? ExtrasRunner.exchange(launch, instance: before.instance, stop: false, paths: paths,
                                               timeout: 4, command: command(.start, 1))
        Thread.sleep(forTimeInterval: 1)
        check("AUR18 the app's next On finds it and starts nobody twice",
              again?.instance == before.instance && status() == before && work().count == 1)
        try choose(HostIntent.stopped, 2)
        try ExtrasRunner.shutdown(launch, instance: before.instance, paths: paths, command: command(.stop, 2))
        check("AUR19 the app's Off still reaches it and its assistants", runner.waitExit(10) == 0 && work().isEmpty)

        // On again. One of them is deleted in Terminal, and then the Mac
        // restarts: the runner and the others end at once, without an Off.
        func start(_ counter: Int, onlyToEnd: Bool = false) throws -> MAChild {
            var next = ExtrasRunner.Launch(owner: launch.owner, mainGeneration: main, drainOnly: onlyToEnd)
            next.binding = launch.binding
            next.binding?.counter = counter
            next.origin = HostContext.newInstanceID()
            next.predecessor = try ExtrasRunner.read(ExtrasRunner.Endpoint.self, ExtrasRunner.address, in: dir)
            launch = next
            return try startRunner()
        }
        try choose(HostIntent.running, 3)
        let next = try start(3)
        defer { next.kill() }
        guard until(60, { shows("work", .running) && shows("up", .running) }) else {
            throw Setup(what: "second start: \(next.output.suffix(600))")
        }
        try deleteInTerminal("up")
        guard let last = work().first?.sidecar?.pid else { throw Setup(what: "work") }
        next.kill()
        _ = kill(last, SIGKILL)
        guard until(10, { work().isEmpty && !AssistantControl.supervisorRunning(paths) }) else { throw Setup(what: "restart") }
        let after = try start(3)
        defer { after.kill() }
        let back = until(60) { shows("work", .running) }
        check("AUR20 after a restart of the Mac the others start again although one was deleted in Terminal before",
              back && after.running && work().count == 1 && work().first?.sidecar?.pid != last,
              String(after.output.suffix(600)))
        check("AUR21 the deleted one's entry is gone then", try ExtrasRunner.workers(in: dir).map { Array($0.keys) } == ["work"])

        /// Another one is deleted, and then only the runner crashes.
        func crash(_ process: MAChild, afterDeleting name: String) throws {
            try AssistantControl.setAutostart(name, true, registryPaths: paths)
            guard until(60, { shows(name, .running) }) else { throw Setup(what: "\(name): \(process.output.suffix(600))") }
            try deleteInTerminal(name)
            process.kill()
            guard work().count == 1 else { throw Setup(what: "crash") }
        }
        try crash(after, afterDeleting: "spare")
        guard let survivor = work().first?.sidecar?.pid else { throw Setup(what: "survivor") }
        let successor = try start(3)
        defer { successor.kill() }
        check("AUR24 after a crash of the runner alone the next one takes over who still runs, and starts nobody twice",
              try until(60) { shows("work", .running) } && successor.running && work().count == 1
                && work().first?.sidecar?.pid == survivor && ExtrasRunner.workers(in: dir).map { Array($0.keys) } == ["work"],
              String(successor.output.suffix(600)))

        // The same once more, and then Off.
        try crash(successor, afterDeleting: "solo")
        try choose(HostIntent.stopped, 4)
        let ending = try start(4, onlyToEnd: true)
        defer { ending.kill() }
        guard until(20, { status()?.drainOnly == true }), let instance = status()?.instance else {
            throw Setup(what: "Off: \(ending.output.suffix(600))")
        }
        try ExtrasRunner.shutdown(launch, instance: instance, paths: paths, command: command(.drain, 4))
        check("AUR22 Off after a crash of the runner ends the others although one was deleted before",
              try ending.waitExit(10) == 0 && work().isEmpty && ExtrasRunner.workers(in: dir)?.isEmpty == true)
        try choose(HostIntent.running, 5)
        let later = try start(5)
        defer { later.kill() }
        check("AUR23 a later On starts them again", until(60) { shows("work", .running) } && work().count == 1,
              String(later.output.suffix(600)))
    }
    #endif
}
