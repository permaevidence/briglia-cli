import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Private, installation-local control. No listener or caller-supplied path.
/// Only the starter retains the random owner capability between launches.
/// Every lock winner creates a fresh instance, including after a crash. Only
/// a runner that goes on in place after an update stays the same one.
enum ExtrasRunner {
    enum Failure: String, Error, Codable { case invalid, unavailable, stale, busy, incomplete }
    enum State: String, Codable {
        case starting, running, waiting, parked, stopped, elsewhere, disabled, stopping, unknown
    }
    struct Row: Codable, Equatable {
        let profile: String
        let generation: String
        let enabled: Bool
        let state: State
        let instance: String?
    }
    struct Status: Codable, Equatable {
        let instance: String
        let mainGeneration: String
        let drainOnly: Bool
        let stopping: Bool
        let registryAvailable: Bool
        let children: [Row]
    }

    /// The starter supplies a private 128-bit capability and the generation
    /// it verified. Recovery for Off is explicitly disarmed from the outset.
    struct Launch: Codable, Equatable {
        let owner: String
        let mainGeneration: String
        let drainOnly: Bool

        var binding: Binding? = nil
        var origin: String? = nil
        var predecessor: Endpoint? = nil

        var valid: Bool { HostContext.isInstanceID(owner) && UUID(uuidString: mainGeneration) != nil }
        var scope: String { proof("owner") }
        func proof(_ text: String) -> String {
            authenticate(owner, "\(mainGeneration)/" + (binding?.scope ?? "") + text)
        }

        /// The capability reaches a runner through this pipe only, never
        /// through its environment.
        func input() throws -> FileHandle {
            let pipe = Pipe()
            let bytes = try JSONEncoder().encode(self)
            guard bytes.count <= 4096 else { throw Failure.unavailable }
            try pipe.fileHandleForWriting.write(contentsOf: bytes)
            try pipe.fileHandleForWriting.close()
            return pipe.fileHandleForReading
        }
    }

    static func authenticate(_ secret: String, _ text: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        return ReleaseSecurity.hex(HMAC<SHA256>.authenticationCode(for: Data("extras-v1/\(text)".utf8), using: key))
    }

    static let launchKey = "BRIGLIA_EXTRAS_LAUNCH"
    static let workerKey = "BRIGLIA_EXTRAS_WORKER"
    /// A runner has it alone. Whoever only looks shares it: a look keeps new
    /// runners out while it reads, and is never taken for a runner itself.
    static let lockName = "supervisor.lock"
    /// Our own runner, started by the first assistant.
    static func ownScope(_ mainGeneration: String) -> String { "cli-\(mainGeneration)" }
    static let address = "extras-runner.json"
    static let inbox = "extras-request.json"
    static let outbox = "extras-reply.json"

    struct Endpoint: Codable, Equatable {
        let scope: String
        let instance: String
        let pid: Int32
        let start: String
        let device: UInt64
        let inode: UInt64
        var origin: String? = nil
        var file: HostDir.FileIdentity { .init(device: device, inode: inode) }

        /// The process that published this address has the lock file open.
        /// The lock itself is not touched.
        func holds(in dir: HostDir) -> Bool {
            pid > 1 && HostContext.isInstanceID(instance) && !start.isEmpty
                && ProcessIdentity.startTime(pid) == start && namedLock(dir) == file
                && SupervisorScan.holds(pid, file) == true
        }

        func live(in dir: HostDir) -> Bool {
            guard holds(in: dir), case .busy = dir.lockOutcome(lockName, waitSeconds: 0, create: false, shared: true)
            else { return false }
            return namedLock(dir) == file
        }
    }

    /// Our own runner, while it runs.
    static func own(in dir: HostDir, main: String) -> Endpoint? {
        guard let endpoint = try? read(Endpoint.self, address, in: dir), endpoint.scope == ownScope(main),
              endpoint.holds(in: dir) else { return nil }
        return endpoint
    }

    static func own(_ paths: AssistantRegistry.Paths) -> (dir: HostDir, runner: Endpoint)? {
        guard let main = registry(paths)?.record(AssistantProfile.defaultName)?.generation,
              let dir = try? directory(paths), let runner = own(in: dir, main: main) else { return nil }
        return (dir, runner)
    }

    /// Who holds the runner lock, for `daemon --all`. `ours`: started by a
    /// first assistant of this very program from its window. `service`: from
    /// its service on Linux. `other`: a runner of somebody else. `unnamed`:
    /// nobody says so. A runner starts or ends just now, somebody looks, or
    /// it is another `daemon --all`, which never publishes an address.
    enum Holder: Equatable { case ours(main: String), service, app, other, unnamed }

    /// Whether a `daemon --all` in another window has the runner lock.
    static func otherWindow(_ paths: AssistantRegistry.Paths) -> Bool {
        guard let dir = try? directory(paths), let file = namedLock(dir) else { return false }
        return SupervisorScan.supervisorRuns(arguments: { pid in
            SupervisorScan.arguments(of: pid).map { $0.contains("--extras-only") ? [] : $0 }
        }, lock: { .value(file) }) == true
    }

    /// Whether anybody besides our own runner has the runner lock. nil: that
    /// can't be told now.
    static func others(_ runner: Endpoint) -> Bool? {
        SupervisorScan.supervisorRuns(arguments: { $0 == runner.pid ? [] : SupervisorScan.arguments(of: $0) },
                                      lock: { .value(runner.file) })
    }

    static func holder(_ paths: AssistantRegistry.Paths, unit: (Int32) -> String? = {
        try? String(contentsOfFile: "/proc/\($0)/cgroup", encoding: .utf8)
    }) -> Holder {
        guard let main = registry(paths)?.record(AssistantProfile.defaultName)?.generation, let dir = try? directory(paths),
              let runner = try? read(Endpoint.self, address, in: dir), runner.holds(in: dir) else { return .unnamed }
        guard runner.scope.hasPrefix(ownScope("")) else { return .app }
        guard runner.scope == ownScope(main) else { return .other }
        guard let program = ProcessIdentity.executable(runner.pid) else { return .unnamed }
        guard program == ProcessIdentity.executable(getpid()) else { return .other }
        return unit(runner.pid)?.contains("/" + AgentServiceSupport.userUnitName) == true ? .service : .ours(main: main)
    }

    /// Our own runner is asked to end. The first assistant under the Mac app
    /// asks it to end once nobody works, and the app's runner then takes its
    /// place. `daemon --all` does the same. An Off in the app asks it to end
    /// at once (`now`). Only the runner named here reads it.
    struct Leave: Codable {
        static let file = "extras-leave.json"
        let runner: String
        let now: Bool
        let pid: Int32
        let start: String

        /// Without `now` it counts only while whoever asked is alive.
        static func read(for runner: Endpoint, in dir: HostDir) -> Leave? {
            guard let leave = try? ExtrasRunner.read(Leave.self, file, in: dir), leave.runner == runner.instance,
                  leave.now || ProcessIdentity.startTime(leave.pid) == leave.start else { return nil }
            return leave
        }

        static func ask(now: Bool, paths: AssistantRegistry.Paths = .live) {
            guard let (dir, runner) = own(paths), let start = ProcessIdentity.startTime(getpid()) else { return }
            if let asked = read(for: runner, in: dir), asked.now || !now { return }
            let leave = Leave(runner: runner.instance, now: now, pid: getpid(), start: start)
            do { try dir.replace(file, with: JSONEncoder().encode(leave)) }
            catch { print("Could not ask the other assistants' runner to end: \(error)") }
        }
    }

    struct Request: Codable, Equatable {
        let instance: String
        let id: String
        let stop: Bool
        let proof: String
        let command: Command?
        init(_ launch: Launch, instance: String, stop: Bool, id: String = HostContext.newInstanceID(),
             command: Command? = nil) {
            self.instance = instance
            self.id = id
            self.stop = stop
            self.command = command
            proof = launch.proof("\(instance)/\(id)/\(stop)" + (command?.message ?? ""))
        }
        func matches(_ launch: Launch, _ endpoint: Endpoint) -> Bool {
            launch.valid && launch.scope == endpoint.scope && instance == endpoint.instance
                && HostContext.isInstanceID(id) && command?.valid != false
                && self == Request(launch, instance: instance, stop: stop, id: id, command: command)
        }
    }

    struct Reply: Codable {
        let request: Request
        let status: Status
        let stopped: Bool
        let proof: String
        let failure: Failure?

        init(_ launch: Launch, request: Request, status: Status, stopped: Bool, failure: Failure? = nil) throws {
            self.request = request
            self.status = status
            self.stopped = stopped
            self.failure = failure
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let bytes = try encoder.encode(status)
            proof = launch.proof("reply/\(request.id)/\(stopped)/\(bytes.base64EncodedString())" + (failure?.rawValue ?? ""))
        }

        func verified(_ launch: Launch, target: Endpoint) throws -> Bool {
            guard request.matches(launch, target), status.instance == target.instance,
                  status.mainGeneration == launch.mainGeneration else { return false }
            return try Reply(launch, request: request, status: status, stopped: stopped, failure: failure).proof == proof
        }
    }

    static func directory(_ paths: AssistantRegistry.Paths) throws -> HostDir {
        let dir = try UpgradeFiles.folder(paths.root, create: false)
        var info = stat()
        guard fstat(dir.descriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              dir.stillNamed() else { throw Failure.unavailable }
        return dir
    }

    static func namedLock(_ dir: HostDir) -> HostDir.FileIdentity? {
        var info = stat()
        guard dir.stillNamed(), fstatat(dir.descriptor, lockName, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0 else { return nil }
        return HostDir.FileIdentity(info)
    }

    static func read<T: Decodable>(_ type: T.Type, _ name: String, in dir: HostDir) throws -> T? {
        let stored = dir.read(name)
        guard dir.stillNamed() else { throw Failure.stale }
        switch stored {
        case .absent: return nil
        case .notKnown: throw Failure.unavailable
        case .value(let data):
            guard let text = String(data: data, encoding: .utf8), (try? StrictJSON.parse(text)) != nil
            else { throw Failure.unavailable }
            return try JSONDecoder().decode(type, from: data)
        }
    }

    /// The extras this runner could not start. The first assistant reads it
    /// for its list. A new runner tries everyone again, so the list counts
    /// only while the process that wrote it is alive.
    struct NotStarted: Codable {
        static let file = "extras-not-started.json"
        let pid: Int32
        let start: String
        let generations: [String]

        static func write(_ generations: [String], _ paths: AssistantRegistry.Paths) throws {
            guard let start = ProcessIdentity.startTime(getpid()) else { throw Failure.unavailable }
            let list = Self(pid: getpid(), start: start, generations: generations)
            try directory(paths).replace(file, with: JSONEncoder().encode(list))
        }

        static func contains(_ generation: String, _ paths: AssistantRegistry.Paths = .live) -> Bool {
            guard let dir = try? directory(paths), let list = try? read(Self.self, file, in: dir) else { return false }
            return list.generations.contains(generation) && ProcessIdentity.startTime(list.pid) == list.start
        }
    }

    /// Synchronous, bounded calls for a local control process. Discovery
    /// (nil instance) is status only. A shutdown timeout is indeterminate.
    static func status(_ launch: Launch, instance: String? = nil,
                       paths: AssistantRegistry.Paths = .live, timeout: Double = 3,
                       validate: () throws -> Void = {}) throws -> Status {
        try exchange(launch, instance: instance, stop: false, paths: paths, timeout: timeout, validate: validate)
    }

    static func shutdown(_ launch: Launch, instance: String,
                         paths: AssistantRegistry.Paths = .live, timeout: Double = 35, command: Command? = nil,
                         validate: () throws -> Void = {}) throws {
        _ = try exchange(launch, instance: instance, stop: true, paths: paths, timeout: timeout,
                         command: command, validate: validate)
    }

    static func exchange(_ launch: Launch, instance: String?, stop: Bool,
                         paths: AssistantRegistry.Paths, timeout: Double, command: Command? = nil,
                         validate: () throws -> Void = {}) throws -> Status {
        guard launch.valid else { throw Failure.stale }
        let dir = try directory(paths)
        guard let client = dir.lock("extras-client.lock", waitSeconds: 0) else { throw Failure.busy }
        defer { client.release() }
        guard let target = try read(Endpoint.self, address, in: dir),
              target.scope == launch.scope, instance == nil || instance == target.instance else { throw Failure.stale }
        // A retry after losing the final answer can confirm that exact
        // shutdown, but a crash, reused lock or new instance cannot.
        func confirmed(_ reply: Reply) throws -> Bool {
            guard stop, reply.request.stop, reply.stopped, reply.failure == nil,
                  reply.request.command?.counter == command?.counter, try reply.verified(launch, target: target),
                  namedLock(dir) == target.file,
                  case .acquired(let free) = dir.lockOutcome(lockName, waitSeconds: 0, create: false, shared: true)
            else { return false }
            defer { free.release() }
            guard namedLock(dir) == target.file, try read(Endpoint.self, address, in: dir) == target
            else { throw Failure.stale }
            return true
        }
        if stop, let previous = try? read(Reply.self, outbox, in: dir), try confirmed(previous) {
            return previous.status
        }
        guard target.live(in: dir) else { throw Failure.stale }
        let request = Request(launch, instance: target.instance, stop: stop, command: command)
        try dir.replace(inbox, with: JSONEncoder().encode(request), validate: validate)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        repeat {
            guard try read(Endpoint.self, address, in: dir) == target, namedLock(dir) == target.file
            else { throw Failure.stale }
            if let reply = try? read(Reply.self, outbox, in: dir) {
                if try confirmed(reply) { return reply.status }
                if reply.request == request, try reply.verified(launch, target: target), target.live(in: dir) {
                    if let failure = reply.failure { throw failure }
                    if !stop { return reply.status }
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw Failure.incomplete
    }

    /// Validate the complete routing table before using any value as a
    /// profile or path. The default has no launch path in this mode.
    static func registry(_ paths: AssistantRegistry.Paths) -> AssistantRegistry.Document? {
        guard let doc = try? AssistantRegistry.read(paths), valid(doc) else { return nil }
        return doc
    }

    static func valid(_ doc: AssistantRegistry.Document) -> Bool {
        guard doc.version == 1, doc.records.count <= AssistantProfile.maxProfiles,
              doc.record(AssistantProfile.defaultName)?.state == "active",
              Set(doc.records.map(\.name)).count == doc.records.count,
              doc.records.allSatisfy({ r in
                  (r.name == AssistantProfile.defaultName || AssistantProfile.isUsableExtraName(r.name))
                      && UUID(uuidString: r.generation) != nil && (r.startRevision ?? 0) >= 0
                      && ["active", "adding", "removing"].contains(r.state)
              }) else { return false }
        return true
    }

    static func enabled(_ doc: AssistantRegistry.Document) -> [AssistantRegistry.Record] {
        doc.records.filter { AssistantProfile.isUsableExtraName($0.name) && $0.state == "active" && $0.autostart }
    }
}

extension ExtrasRunner {
    /// Owned by the supervisor queue. Only the holder of supervisor.lock
    /// allocates tickets, or asks a worker to stop. A runner from Terminal
    /// that nobody else started publishes no address.
    final class Session {
        let dir: HostDir
        let paths: AssistantRegistry.Paths
        let lock: ProfileFileLock
        let launch: Launch?
        let endpoint: Endpoint
        let main: String?
        private(set) var slots: Slots = [:]
        private var answered: Request?
        private var published = false
        private var shutdown: Request?
        private(set) var pending: Request?
        var armedCounter: Int?
        var stopCounter: Int?
        var retries: [String: Command] = [:]
        /// A closing assistant finishes its task first.
        var whenIdle = false

        init(paths: AssistantRegistry.Paths, lock: ProfileFileLock, launch: Launch?, independent: Bool) throws {
            let dir = try directory(paths)
            let generation = registry(paths)?.record(AssistantProfile.defaultName)?.generation
            guard lock.verifyName(), let file = namedLock(dir), let start = ProcessIdentity.startTime(getpid())
            else { throw Failure.unavailable }
            if let launch {
                guard launch.valid, generation == launch.mainGeneration else { throw Failure.stale }
            }
            // Our own runner starts the others only for the first assistant
            // it was opened for. Without the list it would keep the lock for
            // ever and start nobody. Mostly somebody is just saving the list.
            if independent, generation == nil { throw Failure.busy }
            self.dir = dir
            self.paths = paths
            self.lock = lock
            self.launch = launch
            self.armedCounter = launch?.binding?.counter
            self.main = generation
            // The earlier image of this same process, before an update.
            let earlier = launch?.predecessor.flatMap { $0.pid == getpid() && $0.start == start ? $0.instance : nil }
            let instance = earlier ?? HostContext.newInstanceID()
            let scope = launch?.scope ?? (independent ? ownScope(generation ?? instance) : instance)
            endpoint = Endpoint(scope: scope, instance: instance, pid: getpid(), start: start,
                                device: file.device, inode: file.inode, origin: launch?.origin)
            // An empty, unmanaged Terminal runner needs only its ordinary
            // lock. Create worker state on the first actual reservation.
            if launch == nil, !independent, case .absent = dir.read(ledger) { return }
            let admission = try launch?.binding?.admit(running: launch?.drainOnly == false)
            defer { withExtendedLifetime(admission) {} }
            slots = try edit(dir, initialize: true, wait: admission == nil ? 2 : 0) { entries in
                try verify(entries)
                if let admission, let launch {
                    try admission.verify()
                    guard generation == admission.binding.generation,
                          try read(Endpoint.self, address, in: dir) == launch.predecessor,
                          case .vacant(_, let survivors, _) = try vacancies(launch, doc: admission.doc,
                                                                           slots: entries, previous: launch.predecessor),
                          !launch.drainOnly || survivors else { throw Failure.stale }
                    if !launch.drainOnly {
                        for name in Array(entries.keys) {
                            entries[name]?.stopAuthorization = nil
                            entries[name]?.stopCounter = nil
                        }
                    }
                }
                // No unclaimed launch from an earlier lock holder may
                // enter after the new owner has finished reconciliation.
                entries = entries.filter { $0.value.worker.map { !$0.gone } == true }
                return entries
            }
            try admission?.verify()
            guard valid else { throw Failure.stale }
            if launch != nil || independent {
                try dir.replace(address, with: JSONEncoder().encode(endpoint))
                published = true
            }
        }

        var valid: Bool {
            lock.verifyName() && namedLock(dir) == endpoint.file &&
                (!published || (try? read(Endpoint.self, address, in: dir)) == endpoint)
        }

        /// The launch for this runner's own next image. nil while that image
        /// could not take over: an assistant is still coming back or runs
        /// elsewhere, or Briglia is being switched off.
        func successor(_ launch: Launch) -> Launch? {
            guard valid, !launch.drainOnly, var binding = launch.binding, let counter = armedCounter,
                  let doc = registry(paths),
                  case .vacant(_, _, let rows)? = try? vacancies(launch, doc: doc, slots: slots, previous: endpoint),
                  !rows.contains(where: { $0.state == .elsewhere }),
                  (try? binding.admit(running: true, counter: counter)) != nil else { return nil }
            binding.counter = counter
            var next = launch
            next.binding = binding
            next.predecessor = endpoint
            return next
        }

        func owns(_ slot: Slot) -> Bool {
            slot.ticket.scope == endpoint.scope && slot.ticket.mainGeneration == main
        }

        private func verify(_ entries: Slots) throws {
            guard valid else { throw Failure.stale }
            for slot in entries.values where owns(slot) {
                if let launch, launch.binding != nil, slot.ticket.reservation != slot.ticket.seal(launch) {
                    throw Failure.stale
                }
                if let worker = slot.worker, worker.proof != worker.signature(slot.ticket.grant(launch)) {
                    throw Failure.stale
                }
            }
            for (name, old) in slots where owns(old) {
                guard let worker = old.worker else { continue }
                if entries[name]?.ticket != old.ticket || entries[name]?.worker?.instance != worker.instance {
                    guard worker.gone else { throw Failure.stale }
                }
            }
        }

        func refresh() throws {
            guard valid else { throw Failure.stale }
            guard let snapshot = try workers(in: dir) else {
                if launch == nil, slots.isEmpty { return }
                throw Failure.unavailable
            }
            try verify(snapshot)
            slots = snapshot
            if let launch, let request = try? read(Request.self, inbox, in: dir),
               request != answered, request.matches(launch, endpoint),
               try read(Endpoint.self, address, in: dir) == endpoint {
                pending = request
            }
        }

        var stopRequested: Bool { pending?.stop == true }

        func reserve(_ child: Supervisor.Child, admission: Admission? = nil) throws -> Ticket {
            guard valid, let main else { throw Failure.stale }
            var ticket = Ticket(scope: endpoint.scope, runner: endpoint.instance, mainGeneration: main,
                                profile: child.profile, generation: child.generation, id: HostContext.newInstanceID())
            if let launch, launch.binding != nil { ticket.reservation = ticket.seal(launch) }
            try edit(dir, initialize: launch == nil && slots.isEmpty, wait: admission == nil ? 2 : 0) { entries in
                try admission?.verify()
                if launch?.binding != nil {
                    guard admission != nil, entries[ticket.profile].map(owns) != false else { throw Failure.stale }
                }
                guard valid, let doc = registry(paths), ticket.matches(doc),
                      doc.record(ticket.profile)?.autostart == true,
                      entries[ticket.profile]?.worker.map({ $0.gone }) != false else { throw Failure.busy }
                entries[ticket.profile] = Slot(ticket: ticket)
            }
            slots[ticket.profile] = Slot(ticket: ticket)
            return ticket
        }

        /// A stop request never changes an assistant setting. Cancel pending
        /// spawns and wait for each final leader, including a re-exec or a
        /// survivor of a previous runner. Uncertain evidence keeps us here.
        func drain() throws -> Bool {
            guard valid else { throw Failure.stale }
            if launch == nil, slots.isEmpty { return true }
            let admission = try launch?.binding?.admit(running: false, counter: stopCounter)
            slots = try edit(dir, wait: admission == nil ? 2 : 0) { entries in
                try admission?.verify()
                try verify(entries)
                for (name, slot) in entries where owns(slot) {
                    guard let worker = slot.worker, !worker.gone else {
                        entries.removeValue(forKey: name)
                        continue
                    }
                    guard let doc = registry(paths), slot.ticket.matches(doc),
                          worker.enrolled(slot.ticket, paths: paths) else { continue }
                    let grant = slot.ticket.grant(launch)
                    entries[name]?.stopAuthorization = grant.stopProof(instance: worker.instance, counter: stopCounter)
                    entries[name]?.stopCounter = stopCounter
                    entries[name]?.whenIdle = whenIdle ? true : nil
                }
                return entries
            }
            return !slots.values.contains(where: owns)
        }

        func respond(stopped: Bool, failure: Failure? = nil, status: () -> Status) throws {
            if pending?.stop == true, failure == nil { shutdown = pending }
            // A status after an interrupted stop can observe stopping.
            // Keep the exact stop request until its final signed receipt.
            guard let request = (stopped ? shutdown ?? pending : pending), let launch, valid else { return }
            if request.stop && !stopped && failure == nil { pending = nil; answered = request; return }
            let reply = try Reply(launch, request: request, status: status(), stopped: stopped, failure: failure)
            try dir.replace(outbox, with: JSONEncoder().encode(reply))
            answered = request
            pending = nil
        }
    }
}
