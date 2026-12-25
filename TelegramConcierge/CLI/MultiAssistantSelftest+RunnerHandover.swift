import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Moving from Terminal into the Mac app while other assistants run: the
/// runner started from Terminal makes way for the one of the app. The same
/// when `daemon --all` is typed in a second window.
extension ProfileHarness {
    private typealias Runner = ExtrasRunner

    func runnerHandoverSection() {
        do {
            try handoverRules()
            try handoverToWindow()
            try handoverWithoutList()
            handoverOwner()
        } catch { check("runner handover fixture completed", false, "\(error)") }
    }

    private func handoverRules() throws {
        let paths = AssistantRegistry.Paths(root: root.appendingPathComponent("handover"))
        try PrivateStorage.ensureDirectory(paths.root)
        let main = AssistantRegistry.newRecord(name: "default", displayName: "Main")
        let work = AssistantRegistry.newRecord(name: "work", displayName: "Work")
        try AssistantRegistry.write(.init(version: 1, records: [main, work]), paths)
        let saved = try Data(contentsOf: paths.registry)
        let dir = try Runner.directory(paths)
        let doc = try Runner.checkedRegistry(dir)
        let app = Runner.Launch(owner: HostContext.newInstanceID(), mainGeneration: main.generation, drainOnly: false)
        func seen(_ launch: Runner.Launch) throws -> ExtrasAPI.State {
            try Runner.observe(launch, in: dir, doc: doc, scan: { true }).result.state
        }

        // The app looked after the assistants before, and was removed.
        let former = Runner.Endpoint(scope: app.scope, instance: HostContext.newInstanceID(), pid: getpid(), start: "mac:1.0",
                                     device: 1, inode: 1)
        try dir.replace(Runner.ledger, with: JSONEncoder().encode(Runner.Slots()))
        try dir.replace(Runner.address, with: JSONEncoder().encode(former))
        var busy = true
        var settings = Supervisor.Settings()
        settings.registryPaths = paths
        settings.extrasOnly = true
        settings.independent = true
        settings.output = { _ in }
        // Nothing is started from this fixture.
        settings.serviceOwns = { _ in true }
        settings.working = { _ in busy }
        guard case .acquired(let look) = UpgradeFiles.take(paths.root.appendingPathComponent(Runner.lockName), shared: true) else {
            throw Runner.Failure.unavailable
        }
        check("handover: two looks at the same moment don't take each other for a runner",
              try seen(app) == .absent && !AssistantControl.supervisorRunning(paths))
        look.release()
        // What the Mac app is told. `others`: whether somebody else has the
        // runner lock too.
        func told(_ supervisor: Any = true, others: Bool? = false) -> (own: Bool, supervisor: Any?) {
            var facts: [String: Any] = ["supervisor": supervisor]
            Runner.addFacts(to: &facts, presence: .value(true), paths: paths) { _ in others }
            return (facts["own_runner"] as? Bool == true, facts["supervisor"])
        }
        let stranger = told()
        check("handover: a supervisor that isn't our own runner is told as one", !stranger.own && stranger.supervisor as? Bool == true)
        let runner = Supervisor(settings: settings)
        guard runner.acquire() == .ok, let own = Runner.own(in: dir, main: main.generation) else {
            check("handover: our own runner says that it is ours, also after the Mac app was used", false)
            return
        }
        let alone = told()
        check("handover: our own runner says that it is ours, also after the Mac app was used, and app 0.1.5 doesn't take it for one that runs the first assistant",
              alone.own && alone.supervisor as? Bool == false && Runner.own(in: dir, main: work.generation) == nil)
        let both = told(others: true), unsure = told(others: nil), unread = told("not_known")
        check("handover: next to somebody else, or when that can't be told, the answer stays as it was",
              both.own && both.supervisor as? Bool == true && unsure.own && unsure.supervisor as? Bool == true
                && unread.own && unread.supervisor as? String == "not_known")
        check("handover: the app sees our own runner, and does not take it for a stranger's", try seen(app) == .independent)

        // A child of this test stands for the assistant "work".
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["120"]
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        guard let start = ProcessIdentity.startTime(process.processIdentifier) else { throw Runner.Failure.unavailable }
        let ticket = Runner.Ticket(scope: own.scope, runner: own.instance, mainGeneration: main.generation,
                                   profile: work.name, generation: work.generation, id: HostContext.newInstanceID())
        var worker = Runner.Worker(pid: process.processIdentifier, start: start, instance: HostContext.newInstanceID())
        worker.proof = worker.signature(ticket.grant(nil))
        try Runner.edit(dir) { $0[work.name] = .init(ticket: ticket, worker: worker) }

        func ask(_ target: String, now: Bool = false, start: String? = nil) throws {
            let leave = Runner.Leave(runner: target, now: now, pid: getpid(), start: start ?? ProcessIdentity.selfStartTime)
            try dir.replace(Runner.Leave.file, with: JSONEncoder().encode(leave))
        }
        func leaving() -> Bool { runner.tick(); return runner.closing }
        try ask(HostContext.newInstanceID(), now: true)
        let other = leaving()
        try ask(own.instance, start: "gone")
        let dead = leaving()
        check("handover: a request for another runner, or from an assistant that has ended, changes nothing", !other && !dead)
        Runner.Leave.ask(now: false, paths: paths)
        let waits = !leaving() && runner.snapshot[work.name] == "running"
        check("handover: the runner waits until nobody works", try waits && seen(app) == .independent)
        let parting = told()
        check("handover: asked to make way, the runner counts as a supervisor until it has ended, so nobody starts the first assistant in between",
              parting.own && parting.supervisor as? Bool == true)
        Runner.Leave.ask(now: true, paths: paths)
        Runner.Leave.ask(now: false, paths: paths)
        check("handover: Off does not wait, and a later request does not weaken it",
              try Runner.Leave.read(for: own, in: dir)?.now == true && seen(app) == .leaving && leaving() && !runner.finished)

        // The first assistant of the app ends halfway.
        try ask(own.instance)
        check("handover: once closing, the runner does not end before its assistants", leaving() && !runner.finished)
        process.terminate()
        process.waitUntilExit()
        try ask(own.instance, start: "gone")
        let stays = !leaving() && !runner.finished
        runner.tick()
        check("handover: if nobody takes over, the runner stays and looks after everyone again",
              stays && !runner.finished && runner.snapshot[work.name] != nil)
        busy = false
        Runner.Leave.ask(now: false, paths: paths)
        runner.tick()
        check("handover: with nobody working the runner ends, and \"starts automatically\" stays",
              runner.finished && (try? Data(contentsOf: paths.registry)) == saved)
    }

    /// `daemon --all` while the first assistant is open in another window.
    private func handoverToWindow() throws {
        let paths = AssistantRegistry.Paths(root: root.appendingPathComponent("handover-window"))
        try PrivateStorage.ensureDirectory(paths.root)
        let main = AssistantRegistry.newRecord(name: "default", displayName: "Main")
        try AssistantRegistry.write(.init(version: 1, records: [main, AssistantRegistry.newRecord(name: "work", displayName: "Work")]), paths)
        let dir = try Runner.directory(paths)
        let lock = paths.root.appendingPathComponent(Runner.lockName)
        var busy = true
        var lines: [String] = []
        var settings = Supervisor.Settings()
        settings.registryPaths = paths
        settings.output = { _ in }
        // Nothing is started from this fixture.
        settings.serviceOwns = { _ in true }
        settings.working = { _ in busy }
        var own = settings
        own.extrasOnly = true
        own.independent = true
        settings.output = { lines.append($0) }
        var runner: Supervisor? = Supervisor(settings: own)
        guard runner?.acquire() == .ok, let published = try Runner.read(Runner.Endpoint.self, Runner.address, in: dir) else {
            check("handover: `daemon --all` waits for the one who is working, and says for whom", false, "no runner")
            return
        }

        // Only what is proven to be ours is asked.
        func refusal(_ scope: String, start: String? = nil) throws -> String {
            let other = Runner.Endpoint(scope: scope, instance: published.instance, pid: published.pid, start: start ?? published.start,
                                        device: published.device, inode: published.inode)
            try dir.replace(Runner.address, with: JSONEncoder().encode(other))
            let asking = Supervisor(settings: settings)
            var answer: Supervisor.Start?
            _ = until(10) { answer = asking.takeOver(lock); return answer != nil }
            guard case .refused(let why)? = answer else { return "" }
            return why
        }
        let app: String = try refusal(HostContext.newInstanceID())
        let stranger: String = try refusal(Runner.ownScope("another"))
        let gone: String = try refusal(published.scope, start: "gone")
        try dir.replace(Runner.address, with: JSONEncoder().encode(published))
        let service: Runner.Holder = Runner.holder(paths, unit: { _ in "0::/user.slice/app.slice/briglia.service\n" })
        let terminal: Runner.Holder = Runner.holder(paths, unit: { _ in "0::/user.slice/app.slice/briglia@work.service\n" })
        let another = "Another `briglia daemon --all` is already running on this computer."
        let named = app.hasPrefix("The Mac app looks after your assistants.") && stranger == another && gone == another
        let unasked = lines.isEmpty && dir.read(Runner.Leave.file).value == nil
        check("handover: `daemon --all` takes nothing away from the Mac app, from a service or from anybody it can't check, and says who it is",
              named && unasked && service == .service && terminal == .ours(main: main.generation), "\(app) \(stranger) \(gone) \(service) \(lines)")

        var window: Supervisor? = Supervisor(settings: settings)
        func look() -> Supervisor.Start? {
            defer { runner?.tick() }
            return window?.takeOver(lock)
        }
        let waits = look() == nil && look() == nil && runner?.closing == false
        check("handover: `daemon --all` waits for the one who is working, and says for whom",
              waits && lines.count == 2 && lines.last?.contains("Waiting for Work to finish") == true, "\(lines)")
        busy = false
        let asked = look() == nil && runner?.finished == true
        runner = nil
        /// 2: it looks again while it runs. 1: it has just been started.
        /// `beside`: the window is in this process, which the look at other
        /// processes leaves out.
        func firstStartsThem(_ image: Int, beside: Bool = false) -> Bool {
            ExtrasBoot.needed(paths: paths, isDefault: true, owner: .terminalChat, hostPresent: false, image: image,
                              service: { _ in false }, otherWindow: { _ in beside })
        }
        let took = look() == .ok
        let late = Supervisor(settings: own).acquire()
        let quiet = !firstStartsThem(1, beside: true) && !firstStartsThem(2, beside: true)
        check("handover: then the window has them, and a runner that comes late gets nothing", asked && took && late != .ok && quiet, "\(late) \(lines)")
        window = nil
        check("handover: after that window the first assistant starts the others with its own next start, not before",
              !firstStartsThem(2) && firstStartsThem(1))

        // Somebody has the lock for a second and doesn't say who it is.
        try FileManager.default.removeItem(at: paths.root.appendingPathComponent(Runner.address))
        func patient(_ settings: Supervisor.Settings) -> Bool {
            guard case .acquired(let moment) = ProfileFileLock.take(lock) else { return false }
            let wanted = firstStartsThem(1)
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { moment.release() }
            return wanted && Supervisor(settings: settings).acquire() == .ok
        }
        let inWindow = patient(settings)
        let inBackground = patient(own)
        check("handover: a lock that somebody unnamed has for a second stops neither `daemon --all` nor the runner that the first assistant starts",
              inWindow && inBackground, "\(inWindow) \(inBackground)")
    }

    /// Our own runner starts while the list of assistants can't be read.
    private func handoverWithoutList() throws {
        let paths = AssistantRegistry.Paths(root: root.appendingPathComponent("handover-list"))
        try PrivateStorage.ensureDirectory(paths.root)
        let main = AssistantRegistry.newRecord(name: "default", displayName: "Main")
        try AssistantRegistry.write(.init(version: 1, records: [main, AssistantRegistry.newRecord(name: "work", displayName: "Work")]), paths)
        let list: URL = paths.registry
        let saved = try Data(contentsOf: list)
        let dir = try Runner.directory(paths)
        var settings = Supervisor.Settings()
        settings.registryPaths = paths
        settings.extrasOnly = true
        settings.independent = true
        settings.output = { _ in }
        // Nothing is started from this fixture.
        settings.serviceOwns = { _ in true }

        try Data("{".utf8).write(to: list)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { try? saved.write(to: list) }
        var runner: Supervisor? = Supervisor(settings: settings)
        let waited: Supervisor.Start? = runner?.acquire()
        let known = Runner.own(in: dir, main: main.generation) != nil
        check("handover: our own runner waits a moment for a list that can't be read just then, and knows the first assistant",
              waited == Supervisor.Start.ok && known, "\(String(describing: waited)) \(known)")
        runner = nil

        try FileManager.default.removeItem(at: paths.root.appendingPathComponent(Runner.address))
        try Data("{".utf8).write(to: list)
        var late: Supervisor? = Supervisor(settings: settings)
        let refused: Supervisor.Start? = late?.acquire()
        late = nil
        let nobody = !FileManager.default.fileExists(atPath: paths.root.appendingPathComponent(Runner.address).path)
            && !AssistantControl.supervisorRunning(paths)
        try saved.write(to: list)
        let next = Supervisor(settings: settings)
        let again: Supervisor.Start = next.acquire()
        let ended: Bool = refused == Supervisor.Start.refused("Cannot establish extras runner ownership: busy") && nobody
        let ours: Bool = again == Supervisor.Start.ok && Runner.own(in: dir, main: main.generation) != nil
        check("handover: if the list stays unreadable our own runner ends instead of blocking the next On",
              ended && ours, "\(String(describing: refused)) \(nobody) \(again)")
    }

    /// Who looks after Briglia on this Mac, for a Start outside the app.
    private func handoverOwner() {
        func app(_ helpers: [Int32], _ saved: Bool, _ first: UnleasedInstances.LockProbe, parent: Int32? = nil) -> ExtrasBoot.App {
            ExtrasBoot.app(helpers: helpers, saved: saved, first: first, parent: { parent })
        }
        check("handover: with the Mac app in use and Briglia off, an assistant waits for On", app([7], true, .free) == .off)
        check("handover: with Briglia on in the Mac app, the app's runner starts it", app([7], true, .held, parent: 7) == .on)
        check("handover: without the app, or after \"Stop using the app\", it starts as always",
              app([], true, .free) == .none && app([7], false, .free) == .none && app([], true, .held, parent: 7) == .none)
        check("handover: a first assistant from Terminal, or one that cannot be checked, is not the app's",
              app([7], true, .held, parent: 1) == .none && app([7], true, .held) == .none
                && app([7], true, .unknown("busy")) == .none)
    }

    /// The same with real processes, from `extrasProcessChecks`.
    func handoverProcesses(_ lab: ProfileHarness, seams: [String: String]) throws {
        let paths = lab.regPaths
        let before = lab.registryDoc()?.records.map { "\($0.name) \($0.autostart)" }
        var environment = seams
        environment[Runner.launchKey] = "independent"
        guard let runner = lab.startChild(["daemon", "--all", "--extras-only"], extraEnv: environment) else {
            throw Runner.Failure.unavailable
        }
        defer { if runner.running { runner.kill() } }
        func live(_ name: String) -> Int { lab.liveAssistants(lab.extraLeaseDir(name)).count }
        // Each must be past its start, where it begins to follow a request.
        func ready() -> Bool {
            guard let dir = try? Runner.directory(paths), let slots = try? Runner.workers(in: dir) else { return false }
            return live("work") == 1 && live("crashy") == 1
                && ["work", "crashy"].allSatisfy { slots[$0]?.worker?.lease != nil }
        }
        let started = until(40, ready)
        Runner.Leave.ask(now: false, paths: paths)
        check("handover: asked by the first assistant, the runner closes its assistants and ends",
              started && runner.waitExit(40) == 0 && live("work") == 0 && live("crashy") == 0
                && !AssistantControl.supervisorRunning(paths)
                && lab.registryDoc()?.records.map { "\($0.name) \($0.autostart)" } == before)

        // The first assistant is open in its own window all the time.
        guard let background = lab.startChild(["daemon", "--all", "--extras-only"], extraEnv: environment) else {
            throw Runner.Failure.unavailable
        }
        defer { if background.running { background.kill() } }
        let again = until(40, ready)
        let stop = lab.root.appendingPathComponent("window-stop")
        var second = seams
        second["BRIGLIA_TEST_SUPERVISOR_STOP_FILE"] = stop.path
        let hangup = signal(SIGHUP, SIG_DFL)  // these checks themselves may run under `nohup`
        let opened = lab.startChild(["daemon", "--all"], extraEnv: second)
        signal(SIGHUP, hangup)
        guard let window = opened else { throw Runner.Failure.unavailable }
        defer { if window.running { try? Data().write(to: stop); _ = window.waitExit(40); window.kill() } }
        let moved = background.waitExit(60) == 0 && until(40) { live("work") == 1 && live("crashy") == 1 }
        let alone = window.waitFor(20) { $0.contains("running elsewhere (a terminal or a service) — left alone") }
        check("handover: `daemon --all` in a second window takes the others over, each once, and leaves the first assistant alone",
              again && moved && alone && window.running && lab.liveAssistants(lab.defaultMembers).count == 1, String(window.output.suffix(600)))
        kill(window.process.processIdentifier, SIGHUP)
        check("handover: when that window is closed, it says that the first assistant goes on and the others are off",
              window.waitExit(60) == 0 && window.output.contains("goes on in its own window. The others stay off")
                && live("work") == 0 && live("crashy") == 0 && !AssistantControl.supervisorRunning(paths)
                && lab.liveAssistants(lab.defaultMembers).count == 1, String(window.output.suffix(600)))

        // As `nohup` starts it.
        guard let server = lab.startChild(["-c", "trap '' HUP; exec \"$0\" daemon --all", lab.exe.path], extraEnv: second, program: "/bin/sh") else {
            throw Runner.Failure.unavailable
        }
        defer { if server.running { try? Data().write(to: stop); _ = server.waitExit(40); server.kill() } }
        let up = until(40) { live("work") == 1 && live("crashy") == 1 }
        kill(server.process.processIdentifier, SIGHUP)
        Thread.sleep(forTimeInterval: 2)
        let stayed = server.running && live("work") == 1 && live("crashy") == 1
        try Data().write(to: stop)
        check("handover: under nohup a closed window ends nothing", up && stayed && server.waitExit(60) == 0 && live("work") == 0, String(server.output.suffix(600)))
    }
}
