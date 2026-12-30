import BrigliaLink
import Foundation
import NIOPosix

/// The phone gets the list of assistants on every computer: from a service,
/// `briglia daemon`, `daemon --all` or a Terminal chat, and under a Mac app
/// that is too old to run several, with that as the reason.
extension PhoneChannelSelftest {
    static func hostOwnRunner(_ log: TransportLog) {
        typealias Launch = PhoneOperationActivation.Launch
        func start(_ environment: [String: String] = [:], headless: Bool = true) {
            HostContext.setForTesting(HostContext.read(environment: environment, pid: getpid(), headless: headless))
        }
        func request() -> Launch { .picker(production: true, main: true) }
        func connects() -> Bool {
            guard let (state, hosted) = HostContext.directoryLaunch else { return false }
            return Launch.enrollment(state, hosted: hosted).admits(state, hosted: hosted)
        }
        defer { HostContext.setForTesting(nil) }

        let own: [([String: String], Bool)] = [([:], true), ([:], false), ([Supervisor.supervisedKey: "1"], true)]
        log.check("OR1 a daemon, a Terminal chat and the first assistant of daemon --all give the list and connect the others",
                  own.allSatisfy { environment, headless in
                      start(environment, headless: headless)
                      return request().currentDirectory && connects() && DirectoryObservations.creation() == .available
                  })

        let app = [HostContext.hostKey: "mac-app/1", HostContext.nonceKey: "launch",
                   HostContext.featuresKey: "unified_updates,host_api_max=1"]
        start(app)
        log.check("OR2 an app that cannot run several assistants still lets the phone read the list, with the reason",
                  request().currentDirectory && connects() && DirectoryObservations.creation() == .updateHost)
        start(app.merging([HostContext.inheritedKey: "1"]) { $1 })
        let inherited = request().currentDirectory
        start(app.merging([HostContext.featuresKey: "unified_updates,host_api_max=1,runner_v1"]) { $1 })
        log.check("OR3 a child of the app's Briglia, and an app's runner that is not there, give no list",
                  !inherited && !request().currentDirectory && !connects())

        start()
        let before = request()
        let other = Launch.picker(production: true, main: false)
        let lab = Launch.picker(production: false, main: true)
        let kept = before.currentDirectory
        start()
        log.check("OR4 a request from before a restart gets no list, and another assistant never gives one",
                  kept && !before.currentDirectory && !other.currentDirectory && !lab.currentDirectory)
    }

    /// When the phones are told to ask for the list again.
    static func hostListWatch(_ log: TransportLog) {
        typealias Watch = PhoneListWatch
        var entropy = SystemEntropy()
        let computer = LinkSecretKey.generate(entropy: &entropy).publicKey
        let link = LinkSecretKey.generate(entropy: &entropy).publicKey
        func rows(_ state: ComputerDirectory.State, name: String = "Work", character: AssistantCharacter = .ginger,
                  key: LinkPublicKey?) -> [Watch.Row] {
            [.init(id: "default", generation: "g1", name: "Bree", character: .bree, key: computer, state: .free),
             .init(id: "work", generation: "g2", name: name, character: character, key: key, state: state)]
        }
        func list(_ state: ComputerDirectory.State) throws -> ComputerDirectory {
            let first = try AssistantIdentity(id: "default", generation: "g1", key: computer)
            let work = try AssistantIdentity(id: "work", generation: "g2", key: link)
            return try ComputerDirectory(computer: computer, revision: 2, name: "Mac", reason: nil, entries: [
                .init(identity: first, character: .bree, name: "Bree", state: .unknown),
                .init(identity: work, character: .ginger, name: "Work", state: state)])
        }
        do {
            var watch = Watch()
            let quiet = !watch.wantsLook(tick: 5) && !watch.saw(rows(.off, key: link))
            let news = watch.told(try list(.unknown), to: "phone")
            let starting = watch.saw(rows(.unknown, key: nil)), ready = watch.saw(rows(.free, key: link))
            let calm = [ComputerDirectory.State.working, .free, .unknown].map { watch.saw(rows($0, key: link)) }
            log.check("OR7 an assistant that becomes ready is news once, its work and what cannot be seen are none",
                      quiet && !news && !starting && ready && calm == [false, false, false])
            let changes = [watch.saw(rows(.off, key: link)), watch.saw(rows(.failed, key: link)),
                           watch.saw(rows(.failed, name: "Office", key: link)),
                           watch.saw(rows(.failed, name: "Office", character: .tofu, key: link)),
                           watch.saw(rows(.failed, name: "Office", character: .tofu, key: computer)),
                           watch.saw(Array(rows(.off, key: link).prefix(1)))]
            log.check("OR8 off, not started, a name, a picture, a key and a deletion are news", !changes.contains(false), "\(changes)")

            _ = watch.told(try list(.unknown), to: "phone")
            let looks = (0..<200).filter { _ in watch.wantsLook(tick: 1) }.count
            _ = watch.saw(rows(.free, key: link))
            let slow = (1...10).filter { watch.wantsLook(tick: $0) }
            log.check("OR9 every tick is looked at only while one starts, and for a minute at most", looks == Watch.quickLooks && slow == [5, 10],
                      "\(looks) \(slow)")

            watch.missed(by: "phone", tick: 10)
            watch.missed(by: "phone", tick: 11)
            let absent = watch.due(among: ["other"], tick: 11), due = watch.due(among: ["phone", "other"], tick: 11)
            watch.hint(due)
            let told = watch.due(among: ["phone"], tick: 12)
            watch.missed(by: "phone", tick: 13)
            let soon = watch.due(among: ["phone"], tick: 14), later = watch.due(among: ["phone"], tick: 13 + Watch.quickLooks)
            _ = watch.told(try list(.free), to: "phone")
            log.check("OR10 a phone without the list is told once, and again only after a minute without it",
                      absent.isEmpty && due == ["phone"] && told.isEmpty && soon.isEmpty && later == ["phone"]
                        && watch.due(among: ["phone"], tick: 500).isEmpty)
        } catch { log.check("OR7 an assistant that becomes ready is news once, its work and what cannot be seen are none", false, "\(error)") }
    }

    /// The same with real programs: `briglia daemon`, the runner it starts
    /// for the others, and a phone that goes the way of the iPhone app.
    @MainActor static func hostOwnPrograms(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let sent = PhoneLinkService.Departure(), stopped = PhoneLinkService.Departure(), lost = PhoneLinkService.Departure()
        sent.handed(true)
        stopped.handed(false)
        let reports: [Bool?] = [await sent.taken(by: .now()), await stopped.taken(by: .now()), await lost.taken(by: .now())]
        log.check("OR33 an answer that nobody reports on does not hold its question for good", reports == [true, false, nil], "\(reports)")
        do {
            let programs = try OwnPrograms(log, group)
            do { try await programs.run() } catch { log.check("OR5 real programs: every step was possible", false, "\(error)\n\(programs.said)") }
            await programs.finish()
        } catch { log.check("OR5 real programs: every step was possible", false, "\(error)") }
        guard geteuid() != 0 else {
            return print("– OR43 to OR46 (real programs in a folder where the user may not write): NOT CHECKED AS ROOT, who may write everywhere")
        }
        do {
            let programs = try OwnPrograms(log, group, foreign: true)
            do { try await programs.inAForeignFolder() } catch { log.check("OR43 real programs: every step was possible", false, "\(error)\n\(programs.said)") }
            await programs.finish()
        } catch { log.check("OR43 real programs: every step was possible", false, "\(error)") }
    }

    /// Two minutes for one question, so only when asked for by this name.
    static let ownRunnerSavesGroup = "host-own-runner-saves"

    @MainActor static func ownRunnerSaves(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        do {
            let programs = try OwnPrograms(log, group)
            do { try await programs.saves() } catch { log.check("OR40 real programs: every step was possible", false, "\(error)\n\(programs.said)") }
            await programs.finish()
        } catch { log.check("OR40 real programs: every step was possible", false, "\(error)") }
    }

    /// Some minutes, so only when asked for by this name.
    static let ownRunnerLinksGroup = "host-own-runner-links"

    @MainActor static func ownRunnerLinks(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        for kind in OwnPrograms.Linked.allCases {
            do {
                let programs = try OwnPrograms(log, group, linked: kind)
                do { try await programs.throughLinks(kind) } catch {
                    log.check("\(kind.check) real programs: every step was possible", false, "\(programs.step): \(error)\n\(programs.said)")
                }
                await programs.finish()
            } catch { log.check("\(kind.check) real programs: every step was possible", false, "\(error)") }
        }
    }
}

/// The AI of these programs, on this computer: it answers OK, and while it
/// is held it lets a task wait.
private final class SlowBrain: @unchecked Sendable {
    private let server: FakeProviderServer
    private let lock = NSLock()
    private var held = false, count = 0

    init() throws {
        server = try FakeProviderServer()
        server.handler = { [weak self] request in
            guard let self, request.target.hasSuffix("/chat/completions") else { return (404, "{\"error\":{\"message\":\"not here\"}}") }
            self.lock.withLock { self.count += 1 }
            while self.lock.withLock({ self.held }) { usleep(50_000) }
            return (200, FakeProviderAnswers.chatOK)
        }
    }

    var address: String { server.base + "/v1" }
    var tasks: Int { lock.withLock { count } }
    func hold(_ on: Bool) { lock.withLock { held = on } }
    func stop() {
        hold(false)
        server.stop()
    }
}

@MainActor private final class OwnPrograms {
    struct Failed: Error, CustomStringConvertible { let description: String }

    /// What a person may have replaced by a link to a folder elsewhere.
    enum Linked: CaseIterable {
        case settings, data, own, shared, others

        var check: String {
            switch self {
            case .settings: return "OR47"
            case .data: return "OR48"
            case .own: return "OR49"
            case .shared: return "OR50"
            case .others: return "OR51"
            }
        }

        /// The folders in `~/.config` and in `~/.local/share`; an empty
        /// name is that folder itself.
        var folders: (config: [String], data: [String]) {
            switch self {
            case .settings: return ([""], [])
            case .data: return ([], [""])
            case .own: return (["briglia"], ["briglia"])
            case .shared: return ([], ["briglia-shared"])
            case .others: return (["briglia-profiles"], ["briglia-profiles"])
            }
        }

        /// Briglia makes these with the first other assistant.
        var later: Bool { self == .shared || self == .others }
    }

    private let log: TransportLog
    private let lab: ProfileHarness
    private let world: TransportWorld
    private let relay: FakeRelayServer
    private let stop: URL
    private let brain: SlowBrain
    private var environment: [String: String] = [:]
    private var first: MAChild?
    private var serial = 0
    private var listChanges = 0
    /// Seconds between two changes of the list, nil while nobody changes it.
    private var changePause: Double?
    /// How the last question for the AI choices ended.
    private var ended = ""
    /// Where `throughLinks` is.
    private(set) var step = ""

    /// `foreign`: the user may not write in the program's folder.
    init(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, foreign: Bool = false, linked: Linked? = nil) throws {
        self.log = log
        world = TransportWorld(log: log, group: group)
        relay = try FakeRelayServer(loop: group.next(), clock: world.clock)
        lab = try ProfileHarness(only: nil, connecting: true, apart: foreign)
        if foreign { chmod(lab.exe.deletingLastPathComponent().path, 0o555) }
        stop = lab.root.appendingPathComponent("runner-stop")
        brain = try SlowBrain()
        if let linked, !linked.later { try link(linked) }
    }

    /// Each link, and the folder it leads to.
    private func links(_ kind: Linked) -> [(link: String, place: String)] {
        let disk = lab.root.appendingPathComponent("disk").path
        func pairs(_ base: String, _ mark: String, _ names: [String]) -> [(link: String, place: String)] {
            names.map { name in
                if name.isEmpty { return (link: base, place: "\(disk)/\(mark)") }
                return (link: "\(base)/\(name)", place: "\(disk)/\(mark)-\(name)")
            }
        }
        return pairs(lab.configBase, "c", kind.folders.config) + pairs(lab.dataBase, "d", kind.folders.data)
    }

    /// Moves the folders, or makes them there if there are none yet.
    private func link(_ kind: Linked) throws {
        let fm = FileManager.default
        for (link, place) in links(kind) {
            for folder in [link, place] {
                try fm.createDirectory(at: URL(fileURLWithPath: folder).deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            if fm.fileExists(atPath: link) { try fm.moveItem(atPath: link, toPath: place) } else {
                try fm.createDirectory(atPath: place, withIntermediateDirectories: false)
            }
            try fm.createSymbolicLink(atPath: link, withDestinationPath: place)
        }
    }

    /// In one step, so that there is always a link.
    private func turn(_ link: String, to place: String) throws {
        let next = lab.root.appendingPathComponent("next-link").path
        try FileManager.default.createSymbolicLink(atPath: next, withDestinationPath: place)
        guard rename(next, link) == 0 else { throw Failed(description: "the link was not changed") }
    }

    /// The end of what the programs printed, for a failure.
    var said: String { "(the first one printed at last:) \(first?.output.suffix(500) ?? "")\n(the others:) \(others(last: 500))" }

    /// What the runner printed, and each of its assistants.
    private func others(last: Int = .max) -> String {
        let profiles = URL(fileURLWithPath: lab.dataBase).appendingPathComponent("briglia-profiles")
        let ids = ((try? FileManager.default.contentsOfDirectory(atPath: profiles.path)) ?? []).sorted()
        let logs = [AssistantControl.supervisorLogURL(lab.regPaths)] + ids.map { profiles.appendingPathComponent("\($0)/logs/daemon.log") }
        return logs.compactMap { try? String(contentsOf: $0, encoding: .utf8).suffix(last) }.joined(separator: "\n")
    }

    func finish() async {
        // For whoever reads a failure: `said` shows only the end of it.
        try? first?.output.write(to: lab.root.appendingPathComponent("first.log"), atomically: false, encoding: .utf8)
        brain.stop()
        for phone in world.phones { await phone.simulator.stop() }
        first?.kill(SIGTERM)
        try? Data().write(to: stop)
        _ = await transportEventually(40) { !AssistantControl.supervisorRunning(self.lab.regPaths) }
        lab.reapLeasedProcesses()
        lab.purgeProfileDomains()
        chmod(lab.exe.deletingLastPathComponent().path, 0o700)
        lab.cleanup()
        await relay.stop()
    }

    /// Briglia runs in the background, and a phone is connected to it.
    private func start() async throws -> (daemon: MAChild, phone: TransportPhone, computer: LinkPublicKey) {
        try lab.writeDefaultSecrets(["llm_provider": "openai_compatible", "openai_compatible_base_url": brain.address,
                                     "openai_compatible_model": "mock-model", "openai_compatible_api_key": "k",
                                     "assistant_name": "Bree", "user_name": "Test"])
        try await relay.start()
        environment = [PhoneExperiment.key: "1", "BRIGLIA_PHONE_LAB_RELAYS": await relay.address(),
                           "BRIGLIA_TEST_SUPERVISOR_STOP_FILE": stop.path,
                           "BRIGLIA_RUNTIME_STARTUP_PACKS": "0", "BRIGLIA_RUNTIME_STARTUP_PYTHON": "0"]
        guard let daemon = lab.startChild(["daemon"], extraEnv: environment, removeEnv: [AssistantProfile.experimentalKey])
        else { throw Failed(description: "Briglia did not start") }
        first = daemon
        _ = await transportEventually(60) { daemon.output.contains("daemon running") }
        let phone = try await pair()
        guard let hex = await phone.simulator.snapshot().assistant else { throw Failed(description: "the phone is not connected") }
        return (daemon, phone, try LinkPublicKey(hex: hex))
    }

    func run() async throws {
        let (daemon, phone, computer) = try await start()
        func list(with id: String? = nil) async throws -> ComputerDirectory {
            try await ask(phone, "the list of assistants", AssistantDiscovery.directoryRequest) { answer, request in
                guard let list = try AssistantDiscovery.directory(in: answer, for: request, main: computer),
                      id == nil || list.entries.contains(where: { $0.identity.id == id }) else { return nil }
                return list
            }
        }

        let alone = try await list()
        let main = alone.entries[0].identity
        // The first one works, and another AI for it waits for the end.
        let usual = try await ai(phone, main, computer)
        guard let current = usual.providers.first(where: { $0.id == usual.active }),
              let efforts = current.models.first(where: { $0.id == current.model })?.efforts,
              let wanted = efforts.first(where: { $0 != current.effort }) else { throw Failed(description: "nothing else to choose") }
        var trouble = ""
        do { try await chooseWhileWorking(wanted, for: main, on: phone, working: phone, computer) } catch { trouble = "\(error)" }
        let quiet = hints(phone)
        let made = try await send(.create(name: "Work", character: .ginger, choice: nil), to: main, alone.revision, on: phone)
        guard made.result.code == .applied else { throw Failed(description: "New assistant: \(made.result.code.rawValue)") }
        let id = made.result.target.id
        func running() -> Int { lab.liveAssistants(lab.extraLeaseDir(id)).count }
        let started = await transportEventually(60) { running() == 1 }
        log.check("OR5 real programs: a phone makes an assistant from the list, and it runs beside the first one, once",
                  started && alone.canCreate && alone.entries.count == 1 && daemon.running
                    && AssistantControl.supervisorRunning(lab.regPaths), said)
        let ready = try await follow(phone, since: quiet, computer) { Self.ready(id, in: $0) }
        log.check("OR11 real programs: the phone is told when the new assistant is ready, and needs no question of its own",
                  ready.list != nil, "\(ready.answers) \(said)")
        brain.hold(false)
        if trouble.isEmpty {
            let taken = try? await ai(phone, main, computer, effort: wanted, change: .applied)
            // The next choice gives it back what it had.
            let back = try await send(choice(of: current.effort, for: main, on: phone, computer), to: main, nil, on: phone)
            let own = try? await ai(phone, main, computer, effort: current.effort, change: .applied)
            if taken == nil || own == nil { trouble = "taken \(taken != nil), the next one \(back.result.code.rawValue)" }
        }
        log.check("OR38 real programs: an AI chosen for the first assistant while it works is taken, although the first other one was made meanwhile. So is the next",
                  trouble.isEmpty, "\(trouble) \(said)")
        try await inTheWay(phone, computer)

        let work = try await join(id, through: phone, computer)
        try await afterAnUnfinishedSave(phone, computer)
        let bree = try await ai(phone, main, computer), before = try await ai(work.phone, work.identity, computer)
        try await choicesInTheWay(phone, main, work.phone, work.identity, computer)
        guard let row = before.providers.first(where: { $0.id == before.active }), let model = row.models.first(where: { $0.id == row.model }),
              let effort = model.efforts.first(where: { $0 != row.effort }) else { throw Failed(description: "nothing else to choose") }
        let selection = try PickerSelection(provider: row.id, model: model.id, effort: effort, host: model.host)
        let sent = try await send(.pick(AssistantOperation.Choice(basis: before.context.basis, selection: selection)), to: work.identity, nil, on: work.phone)
        guard sent.result.code == .applied else { throw Failed(description: "another AI for Work: \(sent.result.code.rawValue)") }
        let after = try await ai(work.phone, work.identity, computer, effort: effort), other = try await ai(phone, main, computer)
        log.check("OR6 real programs: the phone changes the AI of that assistant, and the first one keeps its own",
                  after.active == before.active && other.active == bree.active && other.providers == bree.providers
                    && running() == 1 && daemon.running, said)
        try await choicesWhileWorking(work, id, computer, efforts: (now: effort, other: row.effort))
        try await changesInTheWay(phone, main, work, id, computer, efforts: (now: effort, other: row.effort))

        // It writes its own copy of a new name, so nobody has to stop it.
        func programs() -> [String] { lab.liveAssistants(lab.extraLeaseDir(id)).map { "\($0.uuid) \($0.sidecar?.pid ?? 0)" } }
        let named = try await list(with: id), oneProgram = programs()
        guard let old = named.entries.first(where: { $0.identity.id == id }) else { throw Failed(description: "Work is not in the list") }
        // Others may read the lock file that the installer makes.
        chmod(placementFile, 0o644)
        let renamed = try await send(.edit(name: "Office", character: nil), to: old.identity, named.revision, on: phone)
        let renamedList = try await list(with: id)
        let office = renamedList.entries.first { $0.identity.id == id }
        log.check("OR17 real programs: the phone gives the running assistant a new name, and the same program goes on",
                  renamed.result.code == .applied && old.name == "Work" && office?.name == "Office" && office?.identity == old.identity
                    && oneProgram.count == 1 && programs() == oneProgram && daemon.running,
                  "\(renamed.result.code.rawValue) \(said)")

        let typed = lab.run(["profiles", "rename", id, "--name", "Studio", "--character", "domino"], extraEnv: environment,
                            removeEnv: [AssistantProfile.experimentalKey])
        let both = try await list(with: id)
        let studio = both.entries.first { $0.identity.id == id }
        log.check("OR18 real programs: Terminal gives it another name and character while it runs, and the phone gets them",
                  typed.status == 0 && studio?.name == "Studio" && studio?.character == .domino && programs() == oneProgram,
                  "\(typed.out) \(said)")

        let beforeHome = hints(phone)
        let second = try await send(.create(name: "Home", character: .tofu, choice: nil), to: main, both.revision, on: phone)
        guard second.result.code == .applied else { throw Failed(description: "a second assistant: \(second.result.code.rawValue)") }
        let home = second.result.target.id
        let three = try await follow(phone, since: beforeHome, computer) { Self.ready(home, in: $0) }
        guard let full = three.list else { throw Failed(description: "the second assistant is not ready: \(three.answers)") }
        // Their folders are found through the list, so look them up before.
        let homeLeases = lab.extraLeaseDir(home), workLeases = lab.extraLeaseDir(id)
        let two = try await delete(home, "Home", in: full, on: phone, computer)
        log.check("OR12 real programs: after one of two is deleted the phone is told, and the list has the other one",
                  two.list?.entries.map(\.identity.id) == [main.id, id] && lab.liveAssistants(homeLeases).isEmpty
                    && lab.liveAssistants(workLeases).count == 1, "\(two.answers) \(said)")
        guard let left = two.list else { return }
        let one = try await delete(id, studio?.name ?? "Office", in: left, on: phone, computer)
        log.check("OR13 real programs: after the last one is deleted the phone gets the first one alone, and can make another",
                  one.list?.entries.map(\.identity.id) == [main.id] && one.list?.canCreate == true
                    && one.list.map { $0.revision > left.revision } == true
                    && lab.liveAssistants(workLeases).isEmpty && daemon.running,
                  "\(one.answers) \(said)")
    }

    private var placementFile: String {
        lab.exe.deletingLastPathComponent().appendingPathComponent(InstallPlacementLock.fileName).path
    }

    /// Installed with `sudo`: nothing about the assistants may depend on
    /// writing beside the program.
    func inAForeignFolder() async throws {
        let (daemon, phone, computer) = try await start()
        func list(with id: String? = nil) async throws -> ComputerDirectory {
            try await ask(phone, "the list of assistants", AssistantDiscovery.directoryRequest) { answer, request in
                guard let list = try AssistantDiscovery.directory(in: answer, for: request, main: computer),
                      id == nil || list.entries.contains(where: { $0.identity.id == id }) else { return nil }
                return list
            }
        }
        let alone = try await list(), quiet = hints(phone)
        let made = try await send(.create(name: "Work", character: .ginger, choice: nil), to: alone.entries[0].identity, alone.revision, on: phone)
        let id = made.result.target.id, leases = lab.extraLeaseDir(id)
        var ready: ComputerDirectory?
        if made.result.code == .applied { ready = try await follow(phone, since: quiet, computer) { Self.ready(id, in: $0) }.list }
        log.check("OR43 real programs in a folder where the user may not write: a phone makes an assistant, and it runs",
                  ready != nil && lab.liveAssistants(leases).count == 1 && !FileManager.default.fileExists(atPath: placementFile),
                  "\(made.result.code.rawValue) \(said)")
        guard let ready, let work = ready.entries.first(where: { $0.identity.id == id }) else { return }

        let running = lab.liveAssistants(leases).map(\.uuid)
        let renamed = try await send(.edit(name: "Office", character: nil), to: work.identity, ready.revision, on: phone)
        let named = try await list(with: id)
        log.check("OR44 the same: the phone gives the running assistant a new name, and the same program goes on",
                  renamed.result.code == .applied && named.entries.contains { $0.identity.id == id && $0.name == "Office" }
                    && lab.liveAssistants(leases).map(\.uuid) == running, "\(renamed.result.code.rawValue) \(said)")

        // Terminal adds one, and `daemon --all` runs all of them.
        let added = lab.run(["profiles", "add", "spare", "--name", "Spare"], extraEnv: environment, removeEnv: [AssistantProfile.experimentalKey])
        daemon.kill(SIGTERM)
        _ = await transportEventually(60) { !daemon.running }
        guard let all = lab.startChild(["daemon", "--all"], extraEnv: environment, removeEnv: [AssistantProfile.experimentalKey])
        else { throw Failed(description: "daemon --all did not start") }
        first = all
        let both = await transportEventually(90) {
            let now = self.lab.liveAssistants(leases).map(\.uuid)
            return now.count == 1 && now != running
        }
        log.check("OR45 the same: Terminal adds an assistant, and daemon --all starts the one that is on",
                  added.status == 0 && both && all.running, "\(added.out) \(said)")

        let now = try await list(with: id)
        let gone = try await delete(id, "Office", in: now, on: phone, computer)
        log.check("OR46 the same: the phone deletes the running assistant",
                  gone.list != nil && lab.liveAssistants(leases).isEmpty && all.running, "\(gone.answers) \(said)")
    }

    /// Everything that the phone does with the assistants, and a restart,
    /// while a folder is a link.
    func throughLinks(_ kind: Linked) async throws {
        let fm = FileManager.default
        step = "start"
        let (daemon, phone, computer) = try await start()
        func list(with id: String? = nil) async throws -> ComputerDirectory {
            try await ask(phone, "the list of assistants", AssistantDiscovery.directoryRequest) { answer, request in
                guard let list = try AssistantDiscovery.directory(in: answer, for: request, main: computer),
                      id == nil || list.entries.contains(where: { $0.identity.id == id }) else { return nil }
                return list
            }
        }
        func programs(_ id: String) -> [String] { lab.liveAssistants(lab.extraLeaseDir(id)).map(\.uuid) }
        func create(_ name: String, _ character: AssistantCharacter) async throws -> String {
            let now = try await list(), quiet = hints(phone)
            let made = try await send(.create(name: name, character: character, choice: nil), to: now.entries[0].identity, now.revision, on: phone)
            guard made.result.code == .applied else { throw Failed(description: made.result.code.rawValue) }
            let id = made.result.target.id
            let told = try await follow(phone, since: quiet, computer) { Self.ready(id, in: $0) }
            guard told.list != nil, programs(id).count == 1 else { throw Failed(description: "it does not run: \(told.answers)") }
            return id
        }

        step = "making the first other one"
        let id = try await create("Work", .ginger)

        step = "a restart with daemon --all"
        daemon.kill(SIGTERM)
        try Data().write(to: stop)
        guard await transportEventually(60, {
            !daemon.running && !AssistantControl.supervisorRunning(self.lab.regPaths) && programs(id).isEmpty
        }) else { throw Failed(description: "Briglia did not stop") }
        if kind.later { try link(kind) }
        try fm.removeItem(at: stop)
        guard let all = lab.startChild(["daemon", "--all"], extraEnv: environment, removeEnv: [AssistantProfile.experimentalKey])
        else { throw Failed(description: "it did not start") }
        first = all
        guard await transportEventually(90, { programs(id).count == 1 }) else { throw Failed(description: "the other one does not run") }

        step = "connecting"
        let work = try await join(id, through: phone, computer)
        step = "another AI"
        let now = try await ai(work.phone, work.identity, computer)
        guard let row = now.providers.first(where: { $0.id == now.active }),
              let other = row.models.first(where: { $0.id == row.model })?.efforts.first(where: { $0 != row.effort })
        else { throw Failed(description: "nothing else to choose") }
        let chosen = try await send(choice(of: other, for: work.identity, on: work.phone, computer), to: work.identity, nil, on: work.phone)
        guard chosen.result.code == .applied else { throw Failed(description: chosen.result.code.rawValue) }
        _ = try await ai(work.phone, work.identity, computer, effort: other)

        step = "a new name"
        let named = try await list(with: id), running = programs(id)
        guard let target = named.entries.first(where: { $0.identity.id == id })?.identity else { throw Failed(description: "not in the list") }
        let renamed = try await send(.edit(name: "Office", character: nil), to: target, named.revision, on: phone)
        let name = try await list(with: id).entries.first { $0.identity.id == id }?.name
        guard renamed.result.code == .applied, name == "Office", running.count == 1, programs(id) == running
        else { throw Failed(description: "\(renamed.result.code.rawValue) \(name ?? "none")") }

        step = "making a second one"
        let home = try await create("Home", .tofu)

        step = "deleting"
        let folders = [lab.configBase, lab.dataBase].map { $0 + "/briglia-profiles" }
        for folder in folders { try Data("mine".utf8).write(to: URL(fileURLWithPath: folder + "/notes.txt")) }
        let neighbour = programs(home), leases = lab.extraLeaseDir(id)
        let gone = try await delete(id, "Office", in: list(with: id), on: phone, computer)
        guard gone.list != nil, lab.liveAssistants(leases).isEmpty, all.running else { throw Failed(description: "\(gone.answers)") }
        log.check("\(kind.check) real programs, with links for \(kind): the phone gets the list, makes assistants, connects, gives another AI and a new name, and deletes. daemon --all runs the others",
                  true)
        let left = try folders.map { try fm.contentsOfDirectory(atPath: $0) }
        let kept = links(kind).filter { (try? fm.destinationOfSymbolicLink(atPath: $0.link)) == $0.place && fm.fileExists(atPath: $0.place) }
        let beside = left.allSatisfy { !$0.contains(id) && $0.contains(home) && $0.contains("notes.txt") }
        log.check("OR52 the same: only the folders of the deleted one are gone. The links, their folders and what is beside stay",
                  beside && kept.count == links(kind).count && neighbour.count == 1 && programs(home) == neighbour,
                  "\(left) \(kept.count) of \(links(kind).count)")

        if kind == .own { try await linkInside(phone, computer) }
        if kind == .own || kind == .shared { try await linkElsewhere(kind, home, phone, computer) }
    }

    private func linkInside(_ phone: TransportPhone, _ computer: LinkPublicKey) async throws {
        step = "a link inside"
        let fm = FileManager.default
        let folder = lab.machineDir + "/" + PhoneOperationStore.folder, aside = lab.root.appendingPathComponent("aside").path
        try fm.moveItem(atPath: folder, toPath: aside)
        try fm.createSymbolicLink(atPath: folder, withDestinationPath: aside)
        let refused = try await once(phone, computer)[0]
        try fm.removeItem(atPath: folder)
        try fm.moveItem(atPath: aside, toPath: folder)
        let again: ComputerDirectory? = try? await ask(phone, "the list of assistants", AssistantDiscovery.directoryRequest) { answer, request in
            try AssistantDiscovery.directory(in: answer, for: request, main: computer)
        }
        log.check("OR53 real programs: a link inside Briglia's folders gives no list, and without it the list is there again",
                  refused == nil && again != nil, "\(refused != nil) \(again != nil) \(said)")
    }

    /// The link is changed while Briglia runs: to a copy of the data, or to
    /// an empty folder instead of what the assistants share.
    private func linkElsewhere(_ kind: Linked, _ id: String, _ phone: TransportPhone, _ computer: LinkPublicKey) async throws {
        step = "a link to another folder"
        let fm = FileManager.default
        guard let (link, place) = links(kind).last, let list = try await once(phone, computer)[0],
              let target = list.entries.first(where: { $0.identity.id == id })?.identity else { throw Failed(description: "no list") }
        let elsewhere = lab.root.appendingPathComponent("elsewhere").path
        try fm.createDirectory(atPath: elsewhere, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        if kind == .own {
            // All but the sockets, which nobody can copy.
            for name in try fm.contentsOfDirectory(atPath: place) { try? fm.copyItem(atPath: place + "/" + name, toPath: elsewhere + "/" + name) }
        }
        // The notes about changes of the assistants, and the list of them.
        func changes() -> [String] {
            let names: [String] = fm.subpaths(atPath: elsewhere) ?? []
            return names.sorted().filter { $0.contains("assistant-operations") || $0.hasPrefix("registry.json") }.map { name in
                let bytes: Data = fm.contents(atPath: "\(elsewhere)/\(name)") ?? Data()
                return "\(name) \(RuntimeFS.sha256(bytes))"
            }
        }
        let before = changes(), saved = try Data(contentsOf: lab.regPaths.registry)
        let assistants = try fm.contentsOfDirectory(atPath: lab.dataBase + "/briglia-profiles").sorted()
        let action: AssistantOperation.Action = kind == .own ? .edit(name: "Elsewhere", character: nil)
            : .create(name: "Elsewhere", character: .domino, choice: nil)
        let earlier = phone.reports.outcomes.count
        try turn(link, to: elsewhere)
        let sent = try? await send(action, to: kind == .own ? target : list.entries[0].identity, list.revision, on: phone)
        let arrived = changes()
        try turn(link, to: place)
        let same = try Data(contentsOf: lab.regPaths.registry) == saved
            && fm.contentsOfDirectory(atPath: lab.dataBase + "/briglia-profiles").sorted() == assistants
        // Silence is no refusal. "uncertain" comes without a result.
        let told = sent?.result.code.rawValue ?? phone.reports.outcomes.dropFirst(earlier).last { $0 == "uncertain" }
        let check = kind == .own ? "OR54" : "OR55"
        print("  \(check): the phone was told \(told ?? "NOTHING")")
        log.check("\(check) real programs: while the link leads to another folder, a change by phone is refused, and nothing of it is there or here",
                  told != nil && sent?.result.code != .applied && arrived == before && same,
                  "\(told ?? "no answer") \(arrived.filter { !before.contains($0) }) \(same) \(said)")
    }

    // MARK: - What the app does

    private static func ready(_ id: String, in list: ComputerDirectory) -> Bool {
        list.entries.contains { $0.identity.id == id && [.free, .working].contains($0.state) }
    }

    /// How often the phone was told that something changed.
    private func hints(_ phone: TransportPhone) -> Int {
        phone.reports.count {
            guard case .notice(let text) = $0 else { return false }
            return (try? ControlMessage(content: text))?.type == .stateChanged
        }
    }

    /// Questions that are asked once, all at the same moment.
    private func once(_ phone: TransportPhone, _ computer: LinkPublicKey, questions: Int = 1,
                      meanwhile: () async -> Void = {}) async throws -> [ComputerDirectory?] {
        let requests = try (0..<questions).map { _ in try AssistantDiscovery.directoryRequest(id: next()) }
        for request in requests { try await phone.simulator.request(request) }
        await meanwhile()
        func answer(_ request: ControlMessage) -> ControlMessage? {
            for case .notice(let text) in phone.reports.reports {
                if let answer = try? ControlMessage(content: text), answer.requestID == request.requestID { return answer }
            }
            return nil
        }
        _ = await transportEventually(10) { requests.allSatisfy { answer($0) != nil } }
        return requests.map { request in
            answer(request).flatMap { try? AssistantDiscovery.directory(in: $0, for: request, main: computer) }
        }
    }

    /// Like the app: one question each time the phone is told, no other.
    private func follow(_ phone: TransportPhone, since: Int, _ computer: LinkPublicKey,
                        until done: (ComputerDirectory) -> Bool) async throws -> (list: ComputerDirectory?, answers: [String]) {
        var seen = since
        var answers: [String] = []
        while answers.count < 8 {
            guard await transportEventually(40, { self.hints(phone) > seen }) else { return (nil, answers + ["not told"]) }
            seen = hints(phone)
            let list = try await once(phone, computer)[0]
            answers.append(list.map { "\($0.revision): " + $0.entries.map(\.state.rawValue).joined(separator: " ") } ?? "no list")
            if let list, done(list) { return (list, answers) }
        }
        return (nil, answers)
    }

    private func delete(_ id: String, _ name: String, in list: ComputerDirectory, on phone: TransportPhone,
                        _ computer: LinkPublicKey) async throws -> (list: ComputerDirectory?, answers: [String]) {
        guard let target = list.entries.first(where: { $0.identity.id == id })?.identity else { throw Failed(description: "\(name) is not in the list") }
        let before = hints(phone)
        let gone = try await send(.delete(confirmedName: name), to: target, list.revision, on: phone)
        guard gone.result.code == .applied else { throw Failed(description: "deleting \(name): \(gone.result.code.rawValue)") }
        return try await follow(phone, since: before, computer) { now in !now.entries.contains { $0.identity.id == id } }
    }

    /// The question of OR22 again and again. A save of the phone link could
    /// end it: that of a reply which waited for the same settings and goes
    /// out with the next tick, just when the AI choices are read. So Work
    /// has a reply ready each time, and its settings are free again at
    /// another moment between two ticks.
    func saves(rounds: Int = 40) async throws {
        let (_, phone, computer) = try await start()
        let alone: ComputerDirectory = try await ask(phone, "the list of assistants", AssistantDiscovery.directoryRequest) { answer, request in
            try AssistantDiscovery.directory(in: answer, for: request, main: computer)
        }
        let quiet = hints(phone)
        let made = try await send(.create(name: "Work", character: .ginger, choice: nil), to: alone.entries[0].identity, alone.revision, on: phone)
        guard made.result.code == .applied else { throw Failed(description: "New assistant: \(made.result.code.rawValue)") }
        let id = made.result.target.id
        _ = try await follow(phone, since: quiet, computer) { Self.ready(id, in: $0) }
        let work = try await join(id, through: phone, computer)
        _ = try await ai(work.phone, work.identity, computer)

        let own = URL(fileURLWithPath: lab.configBase).appendingPathComponent("briglia-profiles/\(id)/secrets.lock")
        let before = hints(work.phone)
        var asked = 0, answered = 0
        var longest = 0.0
        var trouble = ""
        for round in 1...rounds {
            let tasks = brain.tasks, shown = work.phone.reports.shown.count
            brain.hold(true)
            _ = try await work.phone.simulator.say("Hello")
            guard await transportEventually(30, { self.brain.tasks > tasks }) else {
                trouble = "no task in round \(round)"
                break
            }
            let writer = try await hold(own)
            var free = 0.0
            asked += 1
            let found = try await once(work.phone, work.identity, computer) {
                self.brain.hold(false)
                await transportPause(1 + Double(round % 20) / 20)
                free = ProcessInfo.processInfo.systemUptime
                writer.release()
            }
            if found == nil {
                print("  round \(round): \(ended)")
            } else {
                answered += 1
                longest = max(longest, ProcessInfo.processInfo.systemUptime - free)
            }
            guard await transportEventually(30, { work.phone.reports.shown.count > shown }) else {
                trouble = "no reply in round \(round)"
                break
            }
        }
        for (who, output) in [("the first one", first?.output ?? ""), ("the others", others())] {
            for line in output.split(separator: "\n") where line.contains("Phone app: a phone got no") { print("  \(who): \(line)") }
        }
        let numbers = "\(asked - answered) of \(asked) without them, the longest \(String(format: "%.2f", longest)) s after the settings were free, "
            + "told to ask again \(hints(work.phone) - before) times"
        log.check("OR39 real programs: \(rounds) questions get the AI choices of the other one, while its settings are written and a reply waits: \(numbers)",
                  answered == rounds && trouble.isEmpty, "\(trouble) \(said)")
    }

    /// What can be in the way of a question for a moment.
    private func inTheWay(_ phone: TransportPhone, _ computer: LinkPublicKey) async throws {
        let together = try await once(phone, computer, questions: 2)
        log.check("OR14 real programs: questions that come at the same moment all get the list", !together.contains(nil),
                  "\(together.map { $0 != nil }) \(said)")
        let settings = URL(fileURLWithPath: lab.configBase).appendingPathComponent("briglia/secrets.lock")
        for (name, what, file) in [("OR15", "the settings are", settings), ("OR16", "the list of assistants is", lab.regPaths.lock)] {
            let writer = try await hold(file)
            let lists = try await once(phone, computer) {
                await transportPause(1)
                writer.release()
            }
            log.check("\(name) real programs: one question gets the list although \(what) being written for a second", !lists.contains(nil), said)
        }
    }

    /// As a request leaves the record that ended while it was saved.
    private func afterAnUnfinishedSave(_ phone: TransportPhone, _ computer: LinkPublicKey) async throws {
        typealias Store = PhoneOperationStore
        let data = URL(fileURLWithPath: lab.defaultData), confirmed = data.appendingPathComponent(Store.confirmed)
        let whole = try Data(contentsOf: confirmed)
        let index = try Data(contentsOf: data.appendingPathComponent("machine/\(Store.folder)/\(Store.index)"))
        guard let fields = try Store.decode(index).arrayValue, fields.count == 2, let previous = fields[0].stringValue
        else { throw Failed(description: "no request was saved") }
        try PhonePrivateFile.write(Data(previous.utf8), confirmed)
        let lists = try await once(phone, computer)
        log.check("OR42 real programs: a save that ended early is finished at the phone's next question, which gets the list",
                  try !lists.contains(nil) && Data(contentsOf: confirmed) == whole, said)
    }

    /// The same for the AI choices, of the first assistant and of one that
    /// shares its phones, where more files can be in the way.
    private func choicesInTheWay(_ phone: TransportPhone, _ main: AssistantIdentity, _ other: TransportPhone,
                                 _ work: AssistantIdentity, _ computer: LinkPublicKey) async throws {
        let idle = try await everything(phone, main, other, work, computer)
        log.check("OR20 real programs: the list and the AI choices, asked for at the same moment, all come within 2.5 seconds, once, and no phone is told to ask again",
                  idle.quick, "\(idle.report) \(said)")
        let tasks = brain.tasks
        brain.hold(true)
        for asked in [phone, other] { _ = try await asked.simulator.say("Hello") }
        guard await transportEventually(30, { self.brain.tasks > tasks + 1 }) else { throw Failed(description: "no task for both") }
        let working = try await everything(phone, main, other, work, computer)
        brain.hold(false)
        log.check("OR31 real programs: the same while both assistants work", working.quick, "\(working.report) \(said)")
        log.check("OR32 real programs: whatever is reported of an answer, it is sent twice at most", idle.few && working.few,
                  "\(idle.report) \(working.report)")

        let first = URL(fileURLWithPath: lab.configBase).appendingPathComponent("briglia/secrets.lock")
        let own = URL(fileURLWithPath: lab.configBase).appendingPathComponent("briglia-profiles/\(work.id)/secrets.lock")
        let memory = URL(fileURLWithPath: lab.defaultData).appendingPathComponent(MemoryReplacementLock.url.lastPathComponent)
        let moments: [(String, String, TransportPhone, AssistantIdentity, URL)] = [
            ("OR21", "of the first one, while its settings are written", phone, main, first),
            ("OR22", "of the other one, while its settings are written", other, work, own),
            ("OR23", "of the other one, while the first one's settings are written", other, work, first),
            ("OR24", "of the other one, while the list of assistants is written", other, work, lab.regPaths.lock),
            ("OR25", "of the other one, while the first one's memory is held", other, work, memory)
        ]
        for (name, what, asked, target, file) in moments {
            let writer = try await hold(file)
            let found = try await once(asked, target, computer) {
                await transportPause(1)
                writer.release()
            }
            log.check("\(name) real programs: one question gets the AI choices \(what) for a second", found != nil, "\(ended) \(said)")
        }

        // Longer than an answer waits. The phone asks once more only
        // because it is told that something changed.
        let longer: [(String, String, TransportPhone, AssistantIdentity, URL)] = [
            ("OR26", "The first", phone, main, first), ("OR27", "The other", other, work, own)
        ]
        for (name, what, asked, target, file) in longer {
            let before = hints(asked)
            let writer = try await hold(file)
            var found = try await once(asked, target, computer, wait: 4) {
                await transportPause(6)
                writer.release()
            }
            let told = await transportEventually(10) { found != nil || self.hints(asked) > before }
            if told, found == nil { found = try await once(asked, target, computer) }
            log.check("\(name) real programs: settings that are written for 6 s. \(what) assistant tells its phone afterwards, and the AI choices come",
                      found != nil, "told \(told) \(ended) \(said)")
        }

        // The phone connects anew while its question waits, as after a
        // change of the network. That ends the question.
        let before = hints(phone)
        let writer = try await hold(first)
        let early = try await once(phone, main, computer, wait: 1) {
            await transportPause(0.5)
            await phone.simulator.openSession()
            await transportPause(1)
            writer.release()
        }
        let told = await transportEventually(10) { self.hints(phone) > before }
        let then = try await once(phone, main, computer)
        log.check("OR37 real programs: a question that ends with the old connection of its phone. The phone is told to ask again, and the AI choices come",
                  early == nil && told && then != nil, "early \(early != nil) told \(told) \(ended) \(said)")
    }

    /// The list and the AI choices of both assistants, asked for at the
    /// same moment: when each answer came, and how many there were.
    private func everything(_ phone: TransportPhone, _ main: AssistantIdentity, _ other: TransportPhone, _ work: AssistantIdentity,
                            _ computer: LinkPublicKey) async throws -> (quick: Bool, few: Bool, report: String) {
        let list = try AssistantDiscovery.directoryRequest(id: next())
        let choices = try AssistantDiscovery.pickerRequest(id: next()), others = try AssistantDiscovery.pickerRequest(id: next())
        let questions: [(request: ControlMessage, phone: TransportPhone)] = [(list, phone), (choices, phone), (others, other)]
        // What changed just before is told first.
        var told: [Int] = [hints(phone), hints(other)]
        for _ in 0..<5 {
            await transportPause(6)
            let now: [Int] = [hints(phone), hints(other)]
            if now == told { break }
            told = now
        }
        let asked = ProcessInfo.processInfo.systemUptime
        for question in questions { try await question.phone.simulator.request(question.request) }
        var seconds: [Double?] = questions.map { _ in nil }
        _ = await transportEventually(10) {
            for (index, question) in questions.enumerated() where seconds[index] == nil && !self.answers(to: question.request, on: question.phone).isEmpty {
                seconds[index] = ProcessInfo.processInfo.systemUptime - asked
            }
            return !seconds.contains { $0 == nil }
        }
        // Longer than a question is tried, and than a hint would take.
        await transportPause(6)
        let again: [Int] = [hints(phone) - told[0], hints(other) - told[1]]
        let all = questions.map { self.answers(to: $0.request, on: $0.phone) }
        let directory = all[0].first.flatMap { try? AssistantDiscovery.directory(in: $0, for: list, main: computer) }
        let found = all[1].first.flatMap { snapshot(in: $0, for: choices, main, computer) }
        let foundOther = all[2].first.flatMap { snapshot(in: $0, for: others, work, computer) }
        let complete: [Bool] = [directory != nil, found != nil, foundOther != nil]
        let counts: [Int] = all.map(\.count)
        // Less than the three seconds for which an answer is tried again.
        let soon: Bool = seconds.allSatisfy { ($0 ?? 99) < 2.5 }
        let times: [String] = seconds.map { $0.map { String(format: "%.2f", $0) } ?? "none" }
        return (!complete.contains(false) && soon && counts == [1, 1, 1] && again == [0, 0], counts.allSatisfy { $0 <= 2 },
                "complete \(complete) seconds \(times) answers \(counts) told again \(again)")
    }

    private func answers(to request: ControlMessage, on phone: TransportPhone) -> [ControlMessage] {
        phone.reports.reports.compactMap { report in
            guard case .notice(let text) = report, let answer = try? ControlMessage(content: text),
                  answer.requestID == request.requestID else { return nil }
            return answer
        }
    }

    /// A choice for an assistant that is working waits for the end of its
    /// task. It knows the phone only through the first assistant.
    private func choicesWhileWorking(_ work: (phone: TransportPhone, identity: AssistantIdentity), _ id: String, _ computer: LinkPublicKey,
                                     efforts: (now: PickerEffort, other: PickerEffort)) async throws {
        let target = work.identity
        func effort(_ found: PickerSnapshot) -> PickerEffort? { found.providers.first { $0.id == found.active }?.effort }
        func dropped() -> Bool {
            let log = URL(fileURLWithPath: lab.dataBase).appendingPathComponent("briglia-profiles/\(id)/logs/daemon.log")
            return (try? String(contentsOf: log, encoding: .utf8))?.contains("a waiting AI choice was dropped: revoked") == true
        }
        func choose(_ wanted: PickerEffort, on phone: TransportPhone) async throws {
            try await chooseWhileWorking(wanted, for: target, on: phone, working: work.phone, computer)
        }

        try await choose(efforts.other, on: work.phone)
        let waiting = try await ai(work.phone, target, computer)
        // Work itself saves something else in its settings meanwhile.
        let saved = lab.run(["--profile", id, "setup-api", "apply"], extraEnv: environment, removeEnv: [AssistantProfile.experimentalKey],
                            stdin: #"{"identity":{"user_name":"Somebody"}}"#)
        brain.hold(false)
        let applied = try? await ai(work.phone, target, computer, effort: efforts.other, change: .applied)
        log.check("OR28 real programs: an AI chosen while the other assistant works waits, and is taken when its task ends, whatever else was saved",
                  effort(waiting) == efforts.now && waiting.change?.status == .pending && saved.out.contains("\"ok\":true")
                    && applied != nil && !dropped(), "\(saved.out.suffix(300)) \(said)")

        // The list is being written for a second just when the choice is noted.
        let written = writeList(onceChoiceIsNotedBy: id)
        var told = false, how = ""
        do {
            how = String(format: "%.1f s", try await chooseWhileWorking(efforts.now, for: target, on: work.phone, working: work.phone, computer))
            told = true
        } catch { how = "\(error)" }
        written.cancel()
        let inTime = await written.value
        log.check("OR41 real programs: a choice that waits is told as waiting, although the list of assistants is written at that moment",
                  told, "\(how) written \(inTime) \(said)")
        let writer = try await hold(lab.regPaths.lock)
        brain.hold(false)
        await transportPause(4)
        let early = dropped()
        writer.release()
        let later = try? await ai(work.phone, target, computer, effort: efforts.now, change: .applied)
        log.check("OR29 real programs: a task that ends while the list of assistants is written keeps the waiting choice, and it is taken later",
                  !early && later != nil && !dropped(), said)

        let leaving = try await pair()
        let through = try await join(id, through: leaving, computer)
        try await choose(efforts.other, on: through.phone)
        guard case .value(let key) = leaving.store.loadKey() else { throw Failed(description: "the phone lost its key") }
        let removed = lab.run(["phone", "unpair", LinkEnvelope.shortID(of: key.publicKey)], extraEnv: environment,
                              removeEnv: [AssistantProfile.experimentalKey])
        brain.hold(false)
        let gone = await transportEventually(40) { dropped() }
        let kept = try await ai(work.phone, target, computer)
        log.check("OR30 real programs: the waiting choice of a phone that was removed at the first assistant is not taken",
                  removed.status == 0 && gone && effort(kept) == efforts.now, "\(removed.out) \(gone) \(said)")
    }

    /// Writes the list of assistants as soon as this one has noted that a
    /// choice waits: after the decision, before the phone hears of it.
    private func writeList(onceChoiceIsNotedBy id: String) -> Task<Bool, Never> {
        let notes = URL(fileURLWithPath: lab.configBase).appendingPathComponent("briglia-profiles/\(id)/\(SettingsPendingStore.fileName)")
        let list = lab.regPaths.lock
        return Task.detached {
            while !Task.isCancelled {
                if (try? String(contentsOf: notes, encoding: .utf8))?.contains("\"staged\":{") == true,
                   let writer = try? PhonePrivateFile.lock(list, exclusive: true, create: true) {
                    try? await Task.sleep(nanoseconds: 1_300_000_000)
                    writer.release()
                    return true
                }
                try? await Task.sleep(nanoseconds: 200_000)
            }
            return false
        }
    }

    /// The assistant gets a task that doesn't end, and then this choice.
    @discardableResult
    private func chooseWhileWorking(_ wanted: PickerEffort, for target: AssistantIdentity, on phone: TransportPhone,
                                    working: TransportPhone, _ computer: LinkPublicKey) async throws -> Double {
        let tasks = brain.tasks
        brain.hold(true)
        _ = try await working.simulator.say("Hello")
        guard await transportEventually(30, { self.brain.tasks > tasks }) else { throw Failed(description: "no task began") }
        let sent = try await send(choice(of: wanted, for: target, on: phone, computer), to: target, nil, on: phone)
        guard sent.result.code == .pending else { throw Failed(description: "a choice during a task: \(sent.result.code.rawValue)") }
        return sent.seconds
    }

    private func choice(of wanted: PickerEffort, for target: AssistantIdentity, on phone: TransportPhone,
                        _ computer: LinkPublicKey) async throws -> AssistantOperation.Action {
        let now = try await ai(phone, target, computer)
        guard let row = now.providers.first(where: { $0.id == now.active }), let model = row.models.first(where: { $0.id == row.model })
        else { throw Failed(description: "no AI choices") }
        let selection = try PickerSelection(provider: row.id, model: model.id, effort: wanted, host: model.host)
        return .pick(try AssistantOperation.Choice(basis: now.context.basis, selection: selection))
    }

    /// Changes that meet a file in use. They wait like the questions, and
    /// after three seconds the phone hears that it can try again.
    private func changesInTheWay(_ phone: TransportPhone, _ main: AssistantIdentity,
                                 _ work: (phone: TransportPhone, identity: AssistantIdentity), _ id: String, _ computer: LinkPublicKey,
                                 efforts: (now: PickerEffort, other: PickerEffort)) async throws {
        let first = URL(fileURLWithPath: lab.configBase).appendingPathComponent("briglia/secrets.lock")
        let own = URL(fileURLWithPath: lab.configBase).appendingPathComponent("briglia-profiles/\(work.identity.id)/secrets.lock")
        let memory = URL(fileURLWithPath: lab.defaultData).appendingPathComponent(MemoryReplacementLock.url.lastPathComponent)
        /// Sent while somebody writes this file for a second.
        func during(_ file: URL, _ action: AssistantOperation.Action, to target: AssistantIdentity, _ revision: Int64?,
                    on phone: TransportPhone) async throws -> Sent {
            let writer = try await hold(file)
            let release = Task { @MainActor in
                await transportPause(1)
                writer.release()
            }
            defer { release.cancel() }
            return try await send(action, to: target, revision, on: phone)
        }

        // The phone itself sends a change again after 5 s.
        let moments: [(String, URL, TransportPhone, AssistantIdentity, PickerEffort)] = [
            ("Bree, its settings", first, phone, main, efforts.now), ("Work, its settings", own, work.phone, work.identity, efforts.other),
            ("Work, the first one's settings", first, work.phone, work.identity, efforts.now),
            ("Work, the list", lab.regPaths.lock, work.phone, work.identity, efforts.other)
        ]
        var results: [String] = []
        var good = true
        for (what, file, asked, target, wanted) in moments {
            let action = try await choice(of: wanted, for: target, on: asked, computer)
            let sent = try await during(file, action, to: target, nil, on: asked)
            good = good && sent.result.code == .applied && sent.seconds < 5
            results.append("\(what): \(sent.result.code.rawValue) \(String(format: "%.1f", sent.seconds))")
        }
        log.check("OR34 real programs: another AI is taken although the settings or the list of assistants are being written for a second",
                  good, "\(results) \(said)")

        let action = try await choice(of: efforts.now, for: work.identity, on: work.phone, computer)
        let writer = try await hold(memory)
        let refused = try await send(action, to: work.identity, nil, on: work.phone)
        writer.release()
        let kept = try await ai(work.phone, work.identity, computer)
        let again = try await send(choice(of: efforts.now, for: work.identity, on: work.phone, computer), to: work.identity, nil, on: work.phone)
        log.check("OR35 real programs: a choice that something keeps in the way gets the answer to try again, and nothing is changed until then",
                  refused.result.code == .busy && refused.seconds < 5
                    && kept.providers.first { $0.id == kept.active }?.effort == efforts.other && again.result.code == .applied,
                  "\(refused.result.code.rawValue) \(String(format: "%.1f", refused.seconds)) \(again.result.code.rawValue) \(said)")

        // The list changes for the others again and again meanwhile: the
        // first one gets another number for its last Start. A choice that
        // looks at the list just while it is written looks again. One
        // choice seldom meets such a moment, so there are fifteen, the last
        // five with hardly a pause between two changes. After three seconds
        // of looking a choice is refused, and then nothing is changed. On a
        // Linux server that happens to about one in twenty of the first ten
        // (measured with 0.2.88 too), so most of those have to be taken.
        let changes = Task { @MainActor in
            while !Task.isCancelled {
                guard let pause = changePause else { await transportPause(0.02); continue }
                let written: Bool? = try? AssistantRegistry.withLock(lab.regPaths, waitSeconds: 0) { doc in
                    guard let i = doc?.index(AssistantProfile.defaultName) else { return false }
                    let next = (doc?.records[i].startRevision ?? 0) + 1
                    doc?.records[i].startRevision = next
                    return true
                }
                if written == true { listChanges += 1 }
                // Somebody else had the list just then: soon again.
                await transportPause(written == true ? pause : min(pause, 0.05))
            }
        }
        defer { changes.cancel() }
        // A message that comes while the list is in use is not taken, and
        // the iPhone sends it again after 5 s and then after another 15 s.
        // So each choice has 30 s.
        let limit = 30.0
        var wanted = efforts.other, fine = 0, faults: [String] = []
        for (rounds, pause) in [(10, 0.5), (5, 0.05)] {
            var times: [Double] = [], refused = 0
            let earlier = listChanges
            for round in 1...rounds {
                let action = try await choice(of: wanted, for: work.identity, on: work.phone, computer)
                changePause = pause
                let answer = try? await send(action, to: work.identity, nil, on: work.phone)
                changePause = nil
                guard let sent = answer else {
                    faults.append("\(round) at \(pause): no answer, \(work.phone.reports.outcomes.last ?? "nothing")")
                    break
                }
                times.append(sent.seconds)
                var right = false
                if sent.result.code == .applied {
                    right = true
                    wanted = wanted == efforts.now ? efforts.other : efforts.now
                } else if sent.result.code == .busy {
                    let kept = try await ai(work.phone, work.identity, computer)
                    right = kept.providers.first { $0.id == kept.active }?.effort != wanted
                    refused += 1
                }
                if right, sent.seconds < limit { fine += 1 } else {
                    faults.append("\(round) at \(pause): \(sent.result.code.rawValue) \(String(format: "%.1f", sent.seconds))")
                }
            }
            // A quick choice can end before the list has changed. Over all
            // of them it has to change at least once for each.
            let changed = listChanges - earlier
            if changed < rounds { faults.append("only \(changed) changes of the list at \(pause)") }
            if pause > 0.1, refused * 2 >= rounds { faults.append("\(refused) of \(rounds) refused at \(pause)") }
            let slowest = String(format: "%.1f", times.max() ?? 0), slow = times.filter { $0 > 5 }.count
            print("  a change of the list every \(pause) s: \(times.count) choices, \(changed) changes, \(refused) refused, the slowest \(slowest) s, \(slow) over 5 s")
        }
        changes.cancel()
        await changes.value
        log.check("OR56 real programs: fifteen AI choices in a row while the list of assistants changes for the others. Each is taken, or refused with nothing changed",
                  fine == 15 && faults.isEmpty, "\(fine) of 15 \(faults) \(said)")

        // The end of a choice that nobody can make, because the memory is
        // held. When its three seconds are over, the list is in use most of
        // the time. The phone hears that it can try again.
        var answers: [String] = []
        while answers.count < 5, answers.allSatisfy({ $0 == "busy" }) {
            let action = try await choice(of: wanted, for: work.identity, on: work.phone, computer)
            let writer = try await hold(memory)
            let others = Task { @MainActor in
                await transportPause(2)
                for _ in 1...20 {
                    let writing = try? PhonePrivateFile.lock(lab.regPaths.lock, exclusive: true)
                    await transportPause(0.1)
                    writing?.release()
                    await transportPause(0.025)
                }
            }
            let sent = try? await send(action, to: work.identity, nil, on: work.phone)
            await others.value
            writer.release()
            let late = (sent?.seconds ?? 0) >= limit ? " late" : ""
            answers.append(sent.map { $0.result.code.rawValue + late } ?? "no answer, \(work.phone.reports.outcomes.last ?? "nothing")")
        }
        let unchanged = try await ai(work.phone, work.identity, computer)
        log.check("OR57 real programs: the phone hears that it can try again, although the list of assistants is in use just when that is decided",
                  answers == Array(repeating: "busy", count: 5) && unchanged.providers.first { $0.id == unchanged.active }?.effort != wanted,
                  "\(answers) \(said)")

        let guest = try await pair()
        func connecting() async throws -> (AssistantOperation.Action, AssistantIdentity, Int64) {
            var entropy = SystemEntropy()
            let list: ComputerDirectory = try await ask(guest, "the list of assistants", AssistantDiscovery.directoryRequest) { answer, request in
                try AssistantDiscovery.directory(in: answer, for: request, main: computer)
            }
            guard let target = list.entries.first(where: { $0.identity.id == id })?.identity else { throw Failed(description: "Work is not in the list") }
            return (.enroll(device: LinkSecretKey.generate(entropy: &entropy).publicKey), target, list.revision)
        }
        let (early, target, revision) = try await connecting()
        let fence = try await hold(memory)
        let waited = try await send(early, to: target, revision, on: guest)
        fence.release()
        let (later, same, now) = try await connecting()
        let joined = try await during(lab.regPaths.lock, later, to: same, now, on: guest)
        log.check("OR36 real programs: connecting to an assistant waits in the same way, and says to try again when it takes longer",
                  waited.result.code == .busy && joined.result.code == .applied,
                  "\(waited.result.code.rawValue) \(joined.result.code.rawValue) \(said)")
        guard case .value(let key) = guest.store.loadKey() else { throw Failed(description: "the phone lost its key") }
        _ = lab.run(["phone", "unpair", LinkEnvelope.shortID(of: key.publicKey)], extraEnv: environment,
                    removeEnv: [AssistantProfile.experimentalKey])
    }

    private func ai(_ phone: TransportPhone, _ target: AssistantIdentity, _ computer: LinkPublicKey,
                    effort: PickerEffort? = nil, change: PickerSnapshot.Change.Status? = nil) async throws -> PickerSnapshot {
        try await ask(phone, "the AI of \(target.isMain ? "Bree" : "Work")", AssistantDiscovery.pickerRequest) { answer, request in
            guard let found = self.snapshot(in: answer, for: request, target, computer),
                  let row = found.providers.first(where: { $0.id == found.active }), effort == nil || row.effort == effort,
                  change == nil || found.change?.status == change else { return nil }
            return found
        }
    }

    private func once(_ phone: TransportPhone, _ target: AssistantIdentity, _ computer: LinkPublicKey, wait: Double = 10,
                      meanwhile: () async -> Void = {}) async throws -> PickerSnapshot? {
        let request = try AssistantDiscovery.pickerRequest(id: next())
        let asked = ProcessInfo.processInfo.systemUptime, before = hints(phone)
        try await phone.simulator.request(request)
        await meanwhile()
        let reply = await answer(to: request, on: phone, wait: wait)
        let found = reply.flatMap { snapshot(in: $0, for: request, target, computer) }
        ended = "\(reply == nil ? "no answer" : found == nil ? "an answer without them" : "answered") after "
            + String(format: "%.1f s,", ProcessInfo.processInfo.systemUptime - asked) + " told \(hints(phone) - before) times"
        return found
    }

    private func snapshot(in answer: ControlMessage, for request: ControlMessage, _ target: AssistantIdentity,
                          _ computer: LinkPublicKey) -> PickerSnapshot? {
        guard let key = target.key else { return nil }
        return try? AssistantDiscovery.snapshot(in: answer, for: request, assistant: key, computerKey: computer, target: target)
    }

    private func answer(to request: ControlMessage, on phone: TransportPhone, wait: Double = 10) async -> ControlMessage? {
        var found: ControlMessage?
        _ = await transportEventually(wait) {
            for case .notice(let text) in phone.reports.reports where found == nil {
                if let answer = try? ControlMessage(content: text), answer.requestID == request.requestID { found = answer }
            }
            return found != nil
        }
        return found
    }

    /// As a program that is writing holds it.
    private func hold(_ file: URL) async throws -> ProfileFileLock {
        var writer: ProfileFileLock?
        _ = await transportEventually(10) {
            writer = try? PhonePrivateFile.lock(file, exclusive: true)
            return writer != nil
        }
        guard let writer else { throw Failed(description: "no lock: \(file.lastPathComponent)") }
        return writer
    }

    private func next() -> String {
        serial += 1
        return "own-\(serial)"
    }

    /// With a code that Terminal shows.
    private func pair() async throws -> TransportPhone {
        var code: String?
        _ = await transportEventually(60) {
            let printed = self.lab.run(["phone", "pair", "--no-wait"], extraEnv: self.environment, removeEnv: [AssistantProfile.experimentalKey]).out
            code = printed.split(separator: "\n").map(String.init).first { $0.hasPrefix("briglia://pair?") }
            if code == nil { await transportPause(1) }
            return code != nil
        }
        guard let code else { throw Failed(description: "no pairing code") }
        return try await connect(code)
    }

    /// Connects a phone of the first assistant to another one. One that is
    /// only just starting says so, and the app tries again.
    private func join(_ id: String, through phone: TransportPhone, _ computer: LinkPublicKey) async throws
        -> (phone: TransportPhone, identity: AssistantIdentity) {
        var answers: [String] = []
        while answers.count < 10 {
            let (now, target): (ComputerDirectory, AssistantIdentity) = try await ask(phone, "the list of assistants", AssistantDiscovery.directoryRequest) { answer, request in
                try AssistantDiscovery.directory(in: answer, for: request, main: computer).flatMap { list in
                    list.entries.first { $0.identity.id == id }.map { (list, $0.identity) }
                }
            }
            var entropy = SystemEntropy()
            let key = LinkSecretKey.generate(entropy: &entropy)
            let sent = try await send(.enroll(device: key.publicKey), to: target, now.revision, on: phone)
            answers.append(sent.result.code.rawValue)
            guard sent.result.code == .applied else { await transportPause(3); continue }
            return (try await connect(offer(for: sent, on: phone).payload(), key: key), sent.result.target)
        }
        throw Failed(description: "connecting to \(id): \(answers)")
    }

    private func connect(_ code: String, key: LinkSecretKey? = nil) async throws -> TransportPhone {
        let phone = world.makePhone()
        world.phones.append(phone)
        await phone.simulator.start()
        try await phone.simulator.pair(payload: code, reservedForTesting: key)
        guard await transportEventually(30, { await phone.simulator.snapshot().reconciled }) else { throw Failed(description: "a phone did not connect") }
        return phone
    }

    /// No relay keeps a question, and just after a start or a change there
    /// may be no answer yet: asks again until the answer has what is needed.
    private func ask<T>(_ phone: TransportPhone, _ what: String, _ question: (String) throws -> ControlMessage,
                        _ read: (ControlMessage, ControlMessage) throws -> T?) async throws -> T {
        for _ in 0..<15 {
            let request = try question(next())
            try? await phone.simulator.request(request)
            var found: T?
            _ = await transportEventually(4) {
                for case .notice(let text) in phone.reports.reports where found == nil {
                    guard let answer = try? ControlMessage(content: text), answer.requestID == request.requestID else { continue }
                    found = try? read(answer, request)
                }
                return found != nil
            }
            if let found { return found }
        }
        throw Failed(description: "no answer: \(what)")
    }

    private typealias Sent = (request: ControlMessage, result: AssistantOperationResult, seconds: Double)

    /// Sends a change once and waits for its result.
    private func send(_ action: AssistantOperation.Action, to target: AssistantIdentity, _ revision: Int64?,
                      on phone: TransportPhone) async throws -> Sent {
        guard case .value(let key) = phone.store.loadKey(), let first = world.phones.first,
              let hex = await first.simulator.snapshot().assistant else { throw Failed(description: "the phone lost its key") }
        var link = PhoneLink(device: key.publicKey, storage: phone.store.linkStorage)
        link.start()
        guard let assistant = link.assistant, let pairing = link.pairingGeneration else { throw Failed(description: "the phone is not paired") }
        let operation = try AssistantOperation(operationID: next(), computer: LinkPublicKey(hex: hex), target: target, revision: revision, action: action)
        let request = try operation.request(id: next(), on: link)
        let asked = ProcessInfo.processInfo.systemUptime
        try await phone.simulator.request(request)
        var result: AssistantOperationResult?
        _ = await transportEventually(90) {
            for entry in phone.reports.shown where result == nil {
                guard let reply = try? ControlMessage(content: entry.text), reply.requestID == request.requestID else { continue }
                result = try? AssistantOperationResult(reply: reply, for: request, assistant: assistant, pairing: pairing)
            }
            return result != nil
        }
        guard let result else {
            throw Failed(description: "no result: \(operation.action.kind.rawValue), \(phone.reports.outcomes.suffix(3))")
        }
        let seconds = ProcessInfo.processInfo.systemUptime - asked
        print("  \(operation.action.kind.rawValue): \(result.code.rawValue) after \(String(format: "%.1f", seconds)) s")
        return (request, result, seconds)
    }

    /// The simulated phone never reports this message, so it is opened here.
    private func offer(for sent: Sent, on phone: TransportPhone) async throws -> PairingOffer {
        guard case .value(let key) = phone.store.loadKey(), let pairing = sent.request.number("pairing")
        else { throw Failed(description: "the phone lost its key") }
        let computer = sent.result.computer
        var found: PairingOffer?
        _ = await transportEventually(10) {
            let now = self.world.clock.now()
            for event in await self.relay.publishedEvents() where event.kind == GiftWrap.ephemeralKind && found == nil {
                guard let opened = try? GiftWrap.unwrap(event, recipient: key, now: now.seconds, acceptSigner: { $0 == computer }),
                      let envelope = try? LinkEnvelope(rumor: opened.rumor, recipient: key.publicKey),
                      case .control(let message) = envelope.body, message.has("grant") else { continue }
                found = try? AssistantEnrollment.offer(in: message, for: sent.request, result: sent.result, main: computer, pairing: pairing, now: now)
            }
            return found != nil
        }
        guard let found else { throw Failed(description: "no offer for Work") }
        return found
    }
}
