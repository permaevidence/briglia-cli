import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension ProfileHarness {
    func extrasRunnerSection() {
        do {
            try extrasRoutingChecks()
            try runnerLogChecks()
            // Separate roots and preference domains from the existing
            // all-inclusive and upgrade fixtures.
            let lab = try ProfileHarness(only: nil)
            defer {
                lab.reapLeasedProcesses()
                lab.purgeProfileDomains()
                lab.cleanup()
            }
            try extrasProcessChecks(lab)
        } catch { check("extras runner fixture", false, "\(error)") }
    }

    private func extrasRoutingChecks() throws {
        let paths = AssistantRegistry.Paths(root: root.appendingPathComponent("runner-routing"))
        var settings = Supervisor.Settings()
        settings.registryPaths = paths
        let terminal = Supervisor(settings: settings)
        settings.extrasOnly = true
        let extras = Supervisor(settings: settings)
        func boot(_ kind: HostContext.OwnerKind = .terminalDaemon, primary: Bool = true,
                  host: Bool = false, image: Int = 1, created: Bool = false, service: Bool = false) -> Bool {
            ExtrasBoot.needed(paths: paths, isDefault: primary, owner: kind,
                              hostPresent: host, image: image, created: created, service: { _ in service })
        }
        check("extras: absent registry never starts default or creates a solo runner",
              extras.records().isEmpty && !boot() && !FileManager.default.fileExists(atPath: paths.root.path))
        check("extras: Terminal --all retains its default fallback", terminal.records().map(\.name) == ["default"])
        try PrivateStorage.ensureDirectory(paths.root)
        try Data("{".utf8).write(to: paths.registry)
        check("extras: malformed registry fails closed", extras.records().isEmpty && !boot())
        try FileManager.default.removeItem(at: paths.registry)
        try FileManager.default.createDirectory(at: paths.registry, withIntermediateDirectories: false)
        check("extras: non-file registry fails closed", extras.records().isEmpty && !boot())
        try FileManager.default.removeItem(at: paths.registry)
        let main = AssistantRegistry.newRecord(name: "default", displayName: "Main")
        var work = AssistantRegistry.newRecord(name: "work", displayName: "Work")
        func write(_ records: [AssistantRegistry.Record]) throws {
            try AssistantRegistry.write(.init(version: 1, records: records), paths)
        }
        try write([main, work, work])
        check("extras: duplicate id is not routable", extras.records().isEmpty && !boot())
        work.generation = "../default"
        try write([main, work])
        check("extras: malformed generation is not a path", extras.records().isEmpty && !boot())
        work = AssistantRegistry.newRecord(name: "work", displayName: "Work")
        work.autostart = false
        try write([main, work])
        check("extras: all off needs no runner", !boot() && extras.records().isEmpty)
        work.autostart = true
        try write([main, work])
        check("extras: primary chat and daemon reconcile enabled assistants only",
              boot(.terminalChat) && boot() && !boot(.host) && !boot(.supervised)
                && !boot(primary: false) && !boot(host: true) && !boot(image: 2) && !boot(service: true)
                && extras.records() == [work] && terminal.records() == [main, work])
        check("extras: a new assistant also starts after the first one restarted in place, never beside an app or a service",
              boot(image: 2, created: true) && !boot(.host, image: 2, created: true) && !boot(host: true, created: true)
                && !boot(.supervised, created: true) && !boot(created: true, service: true))
        let target = paths.root.appendingPathComponent("unrelated")
        try Data("keep".utf8).write(to: target)
        let lock = paths.root.appendingPathComponent(ExtrasRunner.lockName)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: target)
        check("extras: linked supervisor lock is refused without touching the target",
              extras.acquire() != .ok && (try? Data(contentsOf: target)) == Data("keep".utf8))
        try FileManager.default.removeItem(at: lock)
        let launch = ExtrasRunner.Launch(owner: HostContext.newInstanceID(), mainGeneration: main.generation, drainOnly: true)
        settings.launch = launch
        let holder = Supervisor(settings: settings)
        guard holder.acquire() == .ok else { throw ExtrasRunner.Failure.unavailable }
        let dir = try ExtrasRunner.directory(paths)
        guard let endpoint = try ExtrasRunner.read(ExtrasRunner.Endpoint.self, ExtrasRunner.address, in: dir)
        else { throw ExtrasRunner.Failure.unavailable }
        check("extras: a live lock excludes concurrent starts and primary boot", !boot() && extras.acquire() != .ok)
        let impostor = ExtrasRunner.Launch(owner: HostContext.newInstanceID(), mainGeneration: main.generation, drainOnly: true)
        let forged = ExtrasRunner.Request(impostor, instance: endpoint.instance, stop: true)
        try dir.replace(ExtrasRunner.inbox, with: JSONEncoder().encode(forged))
        holder.tick()
        check("extras: knowing the current instance cannot authorize shutdown",
              !holder.finished && holder.snapshot.isEmpty && dir.read(ExtrasRunner.outbox).value == nil)
        let pending = ExtrasRunner.Ticket(scope: launch.scope, runner: endpoint.instance, mainGeneration: main.generation,
                                          profile: work.name, generation: work.generation, id: HostContext.newInstanceID())
        let grant = pending.grant(launch)
        var claim = ExtrasRunner.Worker(pid: getpid(), start: "initial", instance: HostContext.newInstanceID())
        claim.proof = claim.signature(grant)
        claim = ExtrasRunner.Worker(pid: claim.pid, start: "different", instance: claim.instance, lease: claim.lease, incarnation: claim.incarnation, proof: claim.proof)
        check("extras: a stale process stamp and another owner's worker key cannot authenticate",
              claim.proof != claim.signature(grant) && grant.authorization != pending.grant(impostor).authorization)
        let request = ExtrasRunner.Request(launch, instance: endpoint.instance, stop: true)
        try dir.replace(ExtrasRunner.inbox, with: JSONEncoder().encode(request))
        try FileManager.default.moveItem(at: lock, to: paths.root.appendingPathComponent("old-lock"))
        try Data().write(to: lock)
        holder.tick()
        check("extras: replaced lock fences the old runner before it can answer or launch",
              holder.finished && !endpoint.live(in: dir) && holder.snapshot.isEmpty
                && dir.read(ExtrasRunner.outbox).value == nil)
        work.generation = UUID().uuidString.lowercased()
        try write([main, work])
        check("extras: a replacement with the same name cannot claim the previous launch",
              ExtrasRunner.registry(paths).map { !pending.matches($0) } == true)
        // A crash after reservation but before the final leader entered.
        // The next owner invalidates the ticket before answering Off.
        try ExtrasRunner.edit(dir) { entries in entries[work.name] = .init(ticket: pending) }
        try FileManager.default.removeItem(at: lock)
        let recovery = Supervisor(settings: settings)
        guard recovery.acquire() == .ok else { throw ExtrasRunner.Failure.unavailable }
        recovery.stopAll()
        recovery.tick()
        let slots = try ExtrasRunner.read(ExtrasRunner.Slots.self, ExtrasRunner.ledger, in: dir)
        check("extras: drain-only restart cancels a late child without spawning a replacement",
              recovery.finished && recovery.snapshot.isEmpty && slots?.isEmpty == true)
    }

    private func extrasProcessChecks(_ lab: ProfileHarness) throws {
        guard lab.ensureExtra("work", display: "Work"), lab.ensureExtra("solo", display: "Solo"),
              lab.ensureExtra("crashy", display: "Crashy"),
              lab.ensureExtra("up", display: "Up"), let generation = lab.generation("default"),
              let work = lab.generation("work"), let off = lab.generation("solo")
        else { throw ExtrasRunner.Failure.unavailable }
        let paths = lab.regPaths
        try AssistantControl.setAutostart("solo", false, registryPaths: paths)
        // A missing profile file fails before enrollment, independently
        // of provider setup or worker timing. Restore it for one retry.
        let metadata = AssistantProfile.metadataURL("crashy", environment: lab.env)
        let held = lab.root.appendingPathComponent("held-profile")
        try FileManager.default.moveItem(at: metadata, to: held)
        let launch = ExtrasRunner.Launch(owner: HostContext.newInstanceID(), mainGeneration: generation, drainOnly: false)
        let other = ExtrasRunner.Launch(owner: HostContext.newInstanceID(), mainGeneration: generation, drainOnly: true)
        let args = ["daemon", "--all", "--extras-only"]
        let seams = ["BRIGLIA_TEST_NO_BROWSER_BOOTSTRAP": "1", "BRIGLIA_TEST_SUPERVISOR_BACKOFF": "0.1"]
        var runners: [MAChild] = []
        defer { for child in runners where child.running { child.kill() } }
        func start(_ request: ExtrasRunner.Launch) throws -> MAChild {
            var environment = seams
            environment[ExtrasRunner.launchKey] = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
            guard let child = lab.startChild(args, extraEnv: environment) else { throw ExtrasRunner.Failure.unavailable }
            runners.append(child)
            return child
        }
        func snapshot(_ request: ExtrasRunner.Launch, profile: String = "work", state: ExtrasRunner.State) throws -> ExtrasRunner.Status {
            var found: ExtrasRunner.Status?
            guard until(40, {
                guard let status = try? ExtrasRunner.status(request, paths: paths),
                      status.children.contains(where: { $0.profile == profile && $0.state == state }) else { return false }
                found = status
                return true
            }), let found else { throw ExtrasRunner.Failure.incomplete }
            return found
        }
        func workers(_ name: String) -> [MemberLeases.Entry] { lab.liveAssistants(lab.extraLeaseDir(name)) }
        guard let outside = lab.startChild(["--profile", "up", "__member-probe", "--assistant", "--hold", "360"]) else {
            throw ExtrasRunner.Failure.unavailable
        }
        defer { outside.kill() }
        guard outside.waitFor(15, { $0.contains("\"uuid\"") }) else { throw ExtrasRunner.Failure.incomplete }
        let left = try start(launch), right = try start(launch)
        let first = try snapshot(launch, state: .running)
        guard until(10, { left.running != right.running }) else { throw ExtrasRunner.Failure.incomplete }
        let winner = left.running ? left : right
        let loser = left.running ? right : left
        let row = first.children.first { $0.profile == "work" }
        let original = workers("work")
        check("extras: simultaneous starts yield one lock winner and one enrolled worker",
              loser.waitExit(5) == 1 && original.count == 1 && row?.generation == work && row?.instance != nil
                && lab.liveAssistants(lab.defaultMembers).isEmpty)
        check("extras: off and independently owned rows remain distinct",
              first.children.contains(.init(profile: "solo", generation: off, enabled: false, state: .disabled, instance: nil))
                && first.children.contains { $0.profile == "up" && $0.state == .elsewhere && $0.instance == nil }
                && workers("solo").isEmpty)
        check("extras: wrong starter cannot read or stop this runner",
              (try? ExtrasRunner.status(other, paths: paths)) == nil
                && (try? ExtrasRunner.shutdown(other, instance: first.instance, paths: paths)) == nil
                && winner.running && workers("work") == original)
        let parked = try snapshot(launch, profile: "crashy", state: .parked)
        let crashy = parked.children.first { $0.profile == "crashy" }?.generation ?? ""
        let reported = until(5) { ExtrasRunner.NotStarted.contains(crashy, paths) }
        try FileManager.default.moveItem(at: held, to: metadata)
        try AssistantControl.setAutostart("crashy", true, registryPaths: paths)
        _ = try snapshot(launch, profile: "crashy", state: .running)
        check("extras: isolated failure parks and explicit retry leaves healthy sibling alone",
              workers("crashy").count == 1 && workers("work") == original)
        check("extras: a failed start is listed until the assistant runs, never its healthy sibling",
              reported && !ExtrasRunner.NotStarted.contains(work, paths)
                && until(5) { !ExtrasRunner.NotStarted.contains(crashy, paths) })
        let before = lab.registryDoc()?.records.map { ($0.name, $0.autostart, $0.startRevision) }

        // Crash this test's own direct child. Its final session leader must
        // continue, with the very same lease, through both replacements.
        winner.kill()
        check("extras: stale endpoint is not a live runner", (try? ExtrasRunner.status(launch, paths: paths)) == nil)
        let disjoint = try start(other)
        let foreign = try snapshot(other, state: .elsewhere)
        try ExtrasRunner.shutdown(other, instance: foreign.instance, paths: paths)
        check("extras: another owner's drain never adopts a survivor",
              disjoint.waitExit(10) == 0 && workers("work") == original && outside.running)
        let replacement = try start(launch)
        let again = try snapshot(launch, state: .running)
        check("extras: restart reconciles exact survivor and rejects a stale shutdown",
              again.instance != first.instance && again.children.first(where: { $0.profile == "work" }) == row
                && (try? ExtrasRunner.shutdown(launch, instance: first.instance, paths: paths)) == nil
                && workers("work") == original && replacement.running)
        try ExtrasRunner.shutdown(launch, instance: again.instance, paths: paths)
        try ExtrasRunner.shutdown(launch, instance: again.instance, paths: paths)
        check("extras: cooperative group Off confirms worker and runner exit, leaves foreign owner and flags alone",
              replacement.waitExit(10) == 0 && workers("work").isEmpty && workers("crashy").isEmpty
                && workers("solo").isEmpty && outside.running
                && !AssistantControl.supervisorRunning(paths)
                && lab.registryDoc()?.records.elementsEqual(before ?? [], by: {
                    $0.name == $1.0 && $0.autostart == $1.1 && $0.startRevision == $1.2
                }) == true)

        let stop = lab.root.appendingPathComponent("boot-stop")
        var boot = seams
        boot["BRIGLIA_TEST_SUPERVISOR_STOP_FILE"] = stop.path
        guard let primary = lab.startChild(["daemon"], extraEnv: boot) else { throw ExtrasRunner.Failure.unavailable }
        defer {
            try? Data().write(to: stop)
            primary.kill()
            _ = until(40) { !AssistantControl.supervisorRunning(paths) }
        }
        let started = until(40) {
            workers("work").count == 1 && workers("crashy").count == 1 && AssistantControl.supervisorRunning(paths)
        }
        check("extras: unhosted boot resumes enabled extras only",
              started && primary.running && workers("solo").isEmpty && workers("up").count == 1)
        try Data().write(to: stop)
        check("extras: independent stop leaves no orphan or default duplicate",
              until(40) { !AssistantControl.supervisorRunning(paths) && workers("work").isEmpty && workers("crashy").isEmpty }
                && primary.running && lab.liveAssistants(lab.defaultMembers).count == 1 && outside.running)
        try handoverProcesses(lab, seams: seams)
        check("handover: an assistant open in its own Terminal keeps running", outside.running && workers("up").count == 1)
        try runnerLogProcesses(lab, seams: seams, first: primary)
    }
}
