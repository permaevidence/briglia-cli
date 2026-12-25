import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// A lock that is busy for an instant is not a crash, not a failed status
/// and not an answer about a worker. Real failures count as before.
extension ProfileHarness {
    private typealias Runner = ExtrasRunner
    private typealias Failure = ExtrasRunner.Failure

    func ordinaryWorkerLocksSection() {
        do {
            guard only == "ordinary-worker-locks", root.lastPathComponent.hasPrefix("briglia-pst-"),
                  exe.lastPathComponent == Self.exeName, exe.deletingLastPathComponent().path == root.path,
                  AssistantProfile.isDefault else { throw Failure.invalid }
            try SelftestFolders.use(root)
            try StoragePaths.ensureRootsChecked()
            guard AssistantRegistry.Paths.live.root.path.hasPrefix(root.path + "/") else { throw Failure.invalid }
            try busyLedgerWhileStarting()
            try realFailuresWhileStarting()
            try busyLedgerWhileSupervisorStarts()
            try busyLedgerInWorker()
            try sharedReaders()
            try busyLedgerWhileDeleting()
            try offAndOnAgain()
        } catch { check("ordinary worker locks fixture completed", false, "\(error)") }
    }

    private func refused(_ code: Failure, _ body: () throws -> Void) -> Bool {
        do { try body(); return false } catch { return (error as? Failure) == code }
    }

    // MARK: - Start attempts

    /// A supervisor with one assistant, whose program is a private script
    /// that records each real start.
    private struct Lab {
        final class Said { var lines: [String] = [] }
        let supervisor: Supervisor
        let said: Said
        let paths: AssistantRegistry.Paths
        let dir: HostDir
        let ledgerLock: URL
        let program: URL

        var state: String? { supervisor.snapshot["work"] }
        var starts: Int {
            ((try? String(contentsOfFile: program.path + ".runs", encoding: .utf8)) ?? "").split(separator: "\n").count
        }
    }

    private func makePaths(_ folder: URL) throws -> AssistantRegistry.Paths {
        let paths = AssistantRegistry.Paths(root: folder.appendingPathComponent("shared"))
        try PrivateStorage.ensureDirectory(paths.root)
        try AssistantRegistry.write(.init(version: 1, records: [
            AssistantRegistry.newRecord(name: "default", displayName: "Main"),
            AssistantRegistry.newRecord(name: "work", displayName: "Work")
        ]), paths)
        return paths
    }

    private func makeLab(_ name: String, exits code: Int, parkAfter: Int, independent: Bool = false) throws -> Lab {
        let folder = root.appendingPathComponent("worker-locks-\(name)")
        let paths = try makePaths(folder)
        let program = folder.appendingPathComponent("program")
        try Data("#!/bin/sh\necho run >> \"$0.runs\"\nexit \(code)\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        var settings = Supervisor.Settings()
        settings.registryPaths = paths
        settings.executable = program
        settings.backoff = [0]
        settings.parkAfter = parkAfter
        settings.extrasOnly = true
        settings.independent = independent
        settings.serviceOwns = { _ in false }
        let said = Lab.Said()
        settings.output = { said.lines.append($0) }
        let supervisor = Supervisor(settings: settings)
        guard supervisor.acquire() == .ok else { throw Failure.unavailable }
        return try Lab(supervisor: supervisor, said: said, paths: paths, dir: Runner.directory(paths),
                       ledgerLock: paths.root.appendingPathComponent("extras-workers.lock"), program: program)
    }

    private func reaches(_ state: String, _ lab: Lab) -> Bool {
        until(10) { lab.supervisor.tick(); return lab.state == state }
    }

    private func busyLedgerWhileStarting() throws {
        let lab = try makeLab("busy", exits: 2, parkAfter: 2)
        do {
            let other = try Runner.lockWorkers(lab.dir, wait: 0)
            defer { other.release() }
            // The first pass only registers the assistant. Then as many
            // attempts as the limit allows crashes.
            for _ in 0..<3 { lab.supervisor.tick() }
            var reserved = true
            if case .absent = lab.dir.read(Runner.ledger) { reserved = false }
            check("OWL01 a busy worker ledger starts nothing, reserves nothing and counts no crash",
                  lab.state == "starting" && lab.starts == 0 && !reserved, "\(lab.state ?? "nil") \(lab.starts)")
            let quiet = lab.said.lines.isEmpty
            for _ in 0..<2 { lab.supervisor.tick(now: Date().addingTimeInterval(6)) }
            check("OWL32 a start that waits longer than a moment says so once, with the reason",
                  quiet && lab.said.lines == ["[Work] · not started yet: its files are still in use"], "\(lab.said.lines)")
        }
        check("OWL02 the next pass starts the assistant, and its real crash is the first one counted",
              reaches("waiting", lab) && lab.starts == 1, "\(lab.state ?? "nil") \(lab.starts)")
        check("OWL03 real crashes still park the assistant at the limit",
              reaches("parked", lab) && lab.starts == 2, "\(lab.state ?? "nil") \(lab.starts)")
        lab.supervisor.tick(now: Date().addingTimeInterval(3600))
        check("OWL04 a parked assistant is not started again", lab.state == "parked" && lab.starts == 2)
    }

    private func realFailuresWhileStarting() throws {
        check("OWL30 only a busy lock or a running update is no failed start",
              Supervisor.passing(Failure.busy) && Supervisor.passing(EnrollmentWait.updating) &&
              !Supervisor.passing(Failure.unavailable) && !Supervisor.passing(Failure.stale) &&
              !Supervisor.passing(EnrollmentWait.recovery))

        let paths = try makePaths(root.appendingPathComponent("worker-locks-list"))
        func passing() -> Bool? {
            do { try AssistantRegistry.withLock(paths, waitSeconds: 0) { _ in } } catch { return AssistantChanges.passing(error) }
            return nil
        }
        let free = passing()
        guard case .acquired(let reader) = ProfileFileLock.take(paths.lock, shared: true) else { throw Failure.unavailable }
        let held = passing()
        reader.release()
        try Data("{".utf8).write(to: paths.registry)
        check("OWL31 a list of assistants that somebody uses is over in a moment, a damaged one is an answer",
              free == nil && held == true && passing() == false, "\(String(describing: free)) \(String(describing: held))")

        let later = try makeLab("later", exits: 75, parkAfter: 1)
        let first = reaches("waiting", later) && later.starts == 1
        later.supervisor.tick()
        let kept = later.state == "waiting" && later.starts == 1
        later.supervisor.tick(now: Date().addingTimeInterval(16))
        check("OWL05 a worker that asks for a moment is retried after 15 seconds and never parked",
              first && kept && reaches("waiting", later) && later.starts == 2, "\(later.state ?? "nil") \(later.starts)")

        let broken = try makeLab("broken", exits: 2, parkAfter: 1)
        let target = root.appendingPathComponent("worker-locks-target")
        try Data("keep".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: broken.ledgerLock, withDestinationURL: target)
        check("OWL06 an unusable worker lock is not busy and still counts",
              reaches("parked", broken) && broken.starts == 0 && (try? Data(contentsOf: target)) == Data("keep".utf8),
              broken.state ?? "nil")

        let missing = try makeLab("missing", exits: 2, parkAfter: 1)
        try FileManager.default.removeItem(at: missing.program)
        check("OWL07 a program that cannot be launched still counts", reaches("parked", missing), missing.state ?? "nil")
    }

    /// The supervisor's own start, with a ledger left by an earlier one.
    private func busyLedgerWhileSupervisorStarts() throws {
        let paths = try makePaths(root.appendingPathComponent("worker-locks-supervisor"))
        let dir = try Runner.directory(paths)
        try Runner.edit(dir, initialize: true) { $0 = [:] }
        func start() -> Supervisor.Start {
            var settings = Supervisor.Settings()
            settings.registryPaths = paths
            settings.extrasOnly = true
            settings.output = { _ in }
            return Supervisor(settings: settings).acquire()
        }
        let writer = try Runner.lockWorkers(dir, wait: 0)
        let fd = writer.fd
        // Longer than one attempt waits for the ledger.
        DispatchQueue.global().asyncAfter(deadline: .now() + 2.4) { _ = flock(fd, LOCK_UN) }
        let started = start()
        writer.release()
        check("OWL26 a supervisor waits out a busy ledger at its own start", started == .ok, "\(started)")

        let before = ProcessInfo.processInfo.systemUptime
        let stays: Supervisor.Start
        do {
            let other = try Runner.lockWorkers(dir, wait: 0)
            defer { other.release() }
            stays = start()
        }
        let lock = paths.root.appendingPathComponent("extras-workers.lock")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: paths.registry)
        let unusable = start()
        check("OWL27 a ledger that stays busy or cannot be used still ends the start",
              stays == .refused("Cannot establish extras runner ownership: busy") &&
              unusable == .refused("Cannot establish extras runner ownership: unavailable") &&
              ProcessInfo.processInfo.systemUptime - before < 10,
              "\(stays) \(unusable)")
    }

    /// The real entry of a supervised worker, in a child process that ends
    /// before it becomes a member or opens anything of the assistant.
    private func busyLedgerInWorker() throws {
        guard ensureExtra("work", display: "Work"), let main = generation("default"),
              let work = generation("work") else { throw Failure.unavailable }
        let dir = try Runner.directory(regPaths)
        func ticket() -> Runner.Ticket {
            .init(scope: "worker-locks", runner: HostContext.newInstanceID(), mainGeneration: main,
                  profile: "work", generation: work, id: HostContext.newInstanceID())
        }
        func enter(_ ticket: Runner.Ticket) throws -> Int32? {
            let grant = String(decoding: try JSONEncoder().encode(ticket.grant(nil)), as: UTF8.self)
            guard let child = startChild(["--profile", "work", "daemon"],
                                         extraEnv: [Supervisor.supervisedKey: "1", Runner.workerKey: grant])
            else { throw Failure.unavailable }
            defer { child.kill() }
            return child.waitExit(30)
        }
        let reserved = ticket()
        let untouched: Runner.Slots = ["work": .init(ticket: reserved)]
        try Runner.edit(dir, initialize: true) { $0 = untouched }
        let busy: Int32?
        do {
            let other = try Runner.lockWorkers(dir, wait: 0)
            defer { other.release() }
            busy = try enter(reserved)
        }
        check("OWL08 a worker that finds the ledger busy asks for another moment",
              busy == 75, "\(String(describing: busy))")
        let stale = try enter(ticket())
        check("OWL09 a worker whose launch is no longer current still fails",
              stale == 2, "\(String(describing: stale))")
        check("OWL10 neither attempt touched the reservation",
              try Runner.workers(in: dir) == untouched)
        // Deleted, and another one made with the same name, before the
        // process that was already on its way got here.
        let former = Runner.Ticket(scope: "worker-locks", runner: HostContext.newInstanceID(), mainGeneration: main,
                                   profile: "work", generation: UUID().uuidString.lowercased(), id: HostContext.newInstanceID())
        let kept: Runner.Slots = ["work": .init(ticket: former)]
        try Runner.edit(dir) { $0 = kept }
        let late = try enter(former)
        check("OWL34 a late start of a deleted assistant is refused although its reservation is still there",
              try late == 2 && Runner.workers(in: dir) == kept, "\(String(describing: late))")
        check("OWL11 only a busy ledger asks for a retry",
              ExtrasWorker.exitCode(Failure.busy) == 75 &&
              [Failure.stale, .unavailable, .invalid, .incomplete].allSatisfy { ExtrasWorker.exitCode($0) == 2 })
    }

    // MARK: - Readers

    private func sharedReaders() throws {
        typealias Admission = Runner.Admission
        let paths = AssistantRegistry.Paths(root: root.appendingPathComponent("worker-locks-readers"))
        try PrivateStorage.ensureDirectory(paths.root)
        let main = AssistantRegistry.newRecord(name: "default", displayName: "Main")
        let doc = AssistantRegistry.Document(version: 1, records: [
            main, AssistantRegistry.newRecord(name: "work", displayName: "Work")
        ])
        try AssistantRegistry.write(doc, paths)
        let dir = try Runner.directory(paths)
        func change() throws { try Admission.lock("registry.lock", in: dir, create: false).release() }
        do {
            let one = try Admission.lockRegistry(in: dir)
            defer { one.release() }
            let two = try Admission.lockRegistry(in: dir)
            defer { two.release() }
            let phone = try PhonePrivateFile.lock(paths.lock)
            defer { phone.release() }
            check("OWL12 admissions and other readers of the registry share its lock",
                  one.fd != two.fd && one.verifyName() && two.verifyName())
        }
        do {
            let one = try Admission.lockRegistry(in: dir)
            defer { one.release() }
            check("OWL13 one admission still keeps a registry change out", refused(.busy, change))
        }
        do {
            let writer = try Admission.lock("registry.lock", in: dir, create: false)
            defer { writer.release() }
            check("OWL14 a registry change still keeps an admission out",
                  refused(.busy) { try Admission.lockRegistry(in: dir).release() })
        }

        let launch = Runner.Launch(owner: HostContext.newInstanceID(), mainGeneration: main.generation, drainOnly: false)
        func vacant() throws -> Bool {
            guard case .vacant(nil, false, let rows) = try Runner.observe(launch, in: dir, doc: doc) else { return false }
            return rows.map(\.state) == [.stopped]
        }
        do {
            let look = try Runner.lockWorkers(dir, wait: 0, shared: true)
            defer { look.release() }
            check("OWL15 a status reads the worker ledger beside another reader", try vacant())
            check("OWL16 a ledger change waits for its readers",
                  refused(.busy) { try Runner.edit(dir, initialize: true, wait: 0) { _ in } })
        }
        do {
            let writer = try Runner.lockWorkers(dir, wait: 0)
            defer { writer.release() }
            check("OWL17 a status during a ledger change is busy, not an answer", refused(.busy) { _ = try vacant() })
        }
        let lock = paths.root.appendingPathComponent("extras-workers.lock")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: paths.registry)
        check("OWL18 an unusable ledger lock is told apart from a busy one",
              refused(.unavailable) { try Runner.lockWorkers(dir, wait: 0).release() } &&
              refused(.unavailable) { try Runner.lockWorkers(dir, wait: 0, shared: true).release() })
    }

    // MARK: - Off and On

    /// After every update the runner has its assistants from an earlier one.
    /// Such an assistant is turned off, and on again before it has ended.
    private func offAndOnAgain() throws {
        func starts(again: Bool) throws -> Int {
            let lab = try makeLab("off-\(again)", exits: 0, parkAfter: 5, independent: true)
            guard let doc = Runner.registry(lab.paths), let main = doc.record("default")?.generation,
                  let work = doc.record("work")?.generation, let own = Runner.own(in: lab.dir, main: main)
            else { throw Failure.unavailable }
            // It stands for the assistant and is nobody's child here.
            let shell = Process(), out = Pipe()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", "/bin/sleep 60 >/dev/null 2>&1 & echo $!"]
            shell.standardOutput = out
            try shell.run()
            // Its first words, and no wait for its end: on Linux both last
            // until the sleep has ended, which inherits what Process opens.
            let said = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self)
            guard let pid = Int32(said.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1,
                  let start = ProcessIdentity.startTime(pid) else { throw Failure.unavailable }
            let ticket = Runner.Ticket(scope: own.scope, runner: HostContext.newInstanceID(), mainGeneration: main,
                                       profile: "work", generation: work, id: HostContext.newInstanceID())
            var worker = Runner.Worker(pid: pid, start: start, instance: HostContext.newInstanceID())
            worker.proof = worker.signature(ticket.grant(nil))
            let assistant: Runner.Worker = worker
            defer { if !assistant.gone { kill(pid, SIGKILL) } }
            try Runner.edit(lab.dir, initialize: true) { $0["work"] = .init(ticket: ticket, worker: assistant) }
            lab.supervisor.tick()
            guard lab.state == "running" else { throw Failure.incomplete }

            try AssistantControl.setAutostart("work", false, registryPaths: lab.paths)
            lab.supervisor.tick()
            if again {
                try AssistantControl.setAutostart("work", true, registryPaths: lab.paths)
                lab.supervisor.tick()
            }
            try Runner.edit(lab.dir) { $0["work"]?.cleanExit = true }
            kill(pid, SIGKILL)
            guard until(10, { assistant.gone }) else { throw Failure.incomplete }
            _ = until(again ? 10 : 1) { lab.supervisor.tick(); return lab.starts > 0 }
            for _ in 0..<3 { lab.supervisor.tick() }
            return lab.starts
        }
        let again = try starts(again: true), off = try starts(again: false)
        check("OWL33 turned off and on again before it has ended, an assistant from before the update starts once more; after Off alone it stays off",
              again == 1 && off == 0, "\(again) \(off)")
    }

    // MARK: - Deleting

    private func busyLedgerWhileDeleting() throws {
        let paths = AssistantRegistry.Paths.live
        try PrivateStorage.ensureDirectory(paths.root)
        let dir = try Runner.directory(paths)
        let main = UUID().uuidString.lowercased(), work = UUID().uuidString.lowercased()
        guard let start = ProcessIdentity.startTime(getpid()) else { throw Failure.unavailable }
        func slot(_ profile: String, _ generation: String, start: String) -> Runner.Slot {
            .init(ticket: .init(scope: "worker-locks", runner: HostContext.newInstanceID(), mainGeneration: main,
                                profile: profile, generation: generation, id: HostContext.newInstanceID()),
                  worker: .init(pid: getpid(), start: start, instance: HostContext.newInstanceID()))
        }
        let record = AssistantLifecycle.Receipt(slot: "s", body: "b", computer: "c", main: main, profile: "work",
                                                generation: work, base: 1, kind: "delete", transaction: "t")
        // This process stands in for a live worker. With another start time
        // the same pid is a worker that has exited.
        let live = slot("work", work, start: start), exited = slot("work", work, start: "another start")
        let sibling = slot("health", UUID().uuidString.lowercased(), start: start)
        try Runner.edit(dir, initialize: true) { $0 = ["work": live, "health": sibling] }
        do {
            let look = try Runner.lockWorkers(dir, wait: 0, shared: true)
            defer { look.release() }
            check("OWL19 a delete sees a running worker beside another reader",
                  try !AssistantLifecycle.workerGone(record))
        }
        check("OWL20 a running worker's ticket is not retired",
              try !AssistantLifecycle.workerGone(record, retire: true) && Runner.workers(in: dir)?["work"] == live)
        try Runner.edit(dir) { $0["work"] = exited }
        do {
            let writer = try Runner.lockWorkers(dir, wait: 0)
            defer { writer.release() }
            check("OWL21 a ledger that stays busy is neither gone nor still there",
                  refused(.busy) { _ = try AssistantLifecycle.workerGone(record) } &&
                  refused(.busy) { _ = try AssistantLifecycle.workerGone(record, retire: true) } &&
                  (try? Runner.workers(in: dir))?["work"] == exited)
            let fd = writer.fd
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { _ = flock(fd, LOCK_UN) }
            check("OWL22 a delete looks again and finds that the worker has exited",
                  try AssistantLifecycle.workerGone(record))
        }
        let remaining: Runner.Slots = ["health": sibling]
        check("OWL23 retiring removes only the deleted assistant's ticket",
              try AssistantLifecycle.workerGone(record, retire: true) && Runner.workers(in: dir) == remaining)

        // The same decision also asks whether the instance or a member is
        // still held. Every owner holds these locks alone.
        let data = root.appendingPathComponent("worker-locks-owner")
        try PrivateStorage.ensureDirectory(data)
        let lock = data.appendingPathComponent("instance.lock")
        func held(shared: Bool, _ expected: (UnleasedInstances.LockProbe, ProfileFileLock.Probe)) throws -> Bool {
            guard case .acquired(let holder) = ProfileFileLock.take(lock, shared: shared) else { throw Failure.unavailable }
            defer { holder.release() }
            return UnleasedInstances.probe(data) == expected.0 && ProfileFileLock.probe(lock) == expected.1
        }
        check("OWL24 another probe at the same moment is not an owner", try held(shared: true, (.free, .dead)))
        check("OWL25 an owner is still seen", try held(shared: false, (.held, .live)))
        func seen(shared: Bool, alone: Bool) throws -> Bool {
            guard case .acquired(let holder) = ProfileFileLock.take(lock, shared: shared) else { throw Failure.unavailable }
            defer { holder.release() }
            return try PhoneEnrollmentOwners.held(lock, alone: alone) != nil
        }
        check("OWL28 two looks at an owner's lock do not take each other for the owner",
              try !seen(shared: true, alone: true) && seen(shared: false, alone: true))
        check("OWL29 a lock that its owner shares is still seen as held", try seen(shared: true, alone: false))
    }
}
