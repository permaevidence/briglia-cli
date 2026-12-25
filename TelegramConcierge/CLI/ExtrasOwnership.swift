import Foundation
import CoreFoundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension ExtrasRunner {
    /// An uncontended supervisor lock says nothing about a worker whose
    /// leader died. Only the authenticated ticket AND the live member and
    /// instance leases identify such a worker. Reservations also need drain.
    enum Observation {
        case active(Endpoint)
        case vacant(previous: Endpoint?, survivors: Bool, rows: [Row])
        /// Our own runner from Terminal, or assistants that it left behind.
        /// `leaving`: after an Off it ends without waiting for their work.
        case independent(leaving: Bool)
        case foreign
        case unknown

        var result: ExtrasAPI.Result {
            switch self {
            case .active: return .init(state: .unknown) // requires a fresh challenge
            case .vacant(_, let survivors, let rows):
                return .init(state: survivors ? .unknown : .absent, children: rows)
            case .independent(let leaving): return .init(state: leaving ? .leaving : .independent)
            case .foreign: return .init(state: .foreign)
            case .unknown: return .init(state: .unknown)
            }
        }
    }

    /// The ordinary listing API treats a failed listing as empty. That is
    /// insufficient evidence here, including when a parent is a symlink.
    static func assistants(base: URL, components: [String]) throws -> [MemberLeases.Entry] {
        var path = base
        for component in components {
            path.appendPathComponent(component)
            var info = stat()
            if lstat(path.path, &info) != 0 {
                if errno == ENOENT { return [] }
                throw Failure.unavailable
            }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { throw Failure.unavailable }
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: path.path)
        for name in names where name.hasSuffix(".lock") {
            var info = stat()
            guard lstat(path.appendingPathComponent(name).path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Failure.unavailable }
        }
        let entries = MemberLeases.list(path)
        guard Set(entries.map { $0.uuid + ".lock" }) == Set(names.filter { $0.hasSuffix(".lock") }),
              !entries.contains(where: { $0.probe == .unknown }) else { throw Failure.unavailable }
        return entries.filter { $0.isAssistant && $0.probe == .live }
    }

    static func observe(_ launch: Launch, in dir: HostDir, doc: AssistantRegistry.Document,
                        scan: () -> Bool? = { SupervisorScan.supervisorRuns() }) throws -> Observation {
        let endpoint = try read(Endpoint.self, address, in: dir)
        let file = namedLock(dir)
        let free: ProfileFileLock?
        if let file {
            switch dir.lockOutcome(lockName, waitSeconds: 0, create: false, shared: true) {
            case .busy:
                if let endpoint, endpoint.live(in: dir) {
                    if endpoint.scope == launch.scope { return .active(endpoint) }
                    guard endpoint.scope == ownScope(launch.mainGeneration) else { return .foreign }
                    return .independent(leaving: Leave.read(for: endpoint, in: dir)?.now == true)
                }
                if let endpoint, endpoint.pid > 1, ProcessIdentity.startTime(endpoint.pid) == endpoint.start {
                    return .unknown
                }
                // `daemon --all` and earlier versions publish no address.
                // A contended lock without process evidence is inconclusive.
                return scan() == true && namedLock(dir) == file ? .foreign : .unknown
            case .failed: return .unknown
            case .acquired(let lock): free = lock
            }
        } else {
            var info = stat()
            guard fstatat(dir.descriptor, lockName, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT,
                  endpoint == nil, case .absent = dir.read(ledger) else { return .unknown }
            free = nil
        }
        defer { free?.release() }
        // The lock file's number is not compared here: a restart of the
        // computer can change it, and an ended runner holds nothing.
        if let endpoint {
            guard endpoint.pid > 1, !endpoint.start.isEmpty,
                  HostContext.isInstanceID(endpoint.instance),
                  Worker(pid: endpoint.pid, start: endpoint.start, instance: endpoint.instance).gone
            else { return .unknown }
        }
        let workersLock = try lockWorkers(dir, wait: 0, shared: true)
        defer { workersLock.release() }
        let stored = try workers(in: dir)
        guard endpoint == nil || stored != nil else { return .unknown }
        let vacancies = try vacancies(launch, doc: doc, slots: stored ?? [:], previous: endpoint)
        guard dir.stillNamed(), namedLock(dir) == file, try read(Endpoint.self, address, in: dir) == endpoint
        else { return .unknown }
        return vacancies
    }

    static func vacancies(_ launch: Launch, doc: AssistantRegistry.Document, slots: Slots, previous: Endpoint?,
                          occupants: (AssistantRegistry.Record) throws -> [MemberLeases.Entry] = ExtrasRunner.occupants,
                          enrolled: (Worker, Ticket) -> Bool = { $0.enrolled($1, paths: .live) }) throws -> Observation {
        var survivors = false
        var rows: [Row] = []
        // The runner lock is free. What an earlier runner of another owner
        // left behind, or an assistant that was deleted since, counts only
        // while its process may still be there: the next runner drops the
        // rest, also a start that was never claimed.
        let slots = slots.filter {
            ($0.value.ticket.scope == launch.scope && $0.value.ticket.matches(doc)) || $0.value.worker?.gone == false
        }
        for slot in slots.values {
            guard slot.ticket.scope == launch.scope else {
                return slot.ticket.scope == ownScope(launch.mainGeneration) ? .independent(leaving: false) : .foreign
            }
            guard slot.ticket.matches(doc), slot.ticket.mainGeneration == launch.mainGeneration else { return .unknown }
            if launch.binding != nil, slot.ticket.reservation != slot.ticket.seal(launch) { return .unknown }
            if let worker = slot.worker {
                guard worker.proof == worker.signature(slot.ticket.grant(launch)) else { return .unknown }
            }
        }
        for r in doc.records where r.name != AssistantProfile.defaultName {
            let users = try occupants(r)
            var state: State = r.autostart ? .stopped : .disabled
            var instance: String?
            if let slot = slots[r.name], let worker = slot.worker, !worker.gone {
                guard users.count == 1, users[0].uuid == worker.lease, enrolled(worker, slot.ticket) else { return .unknown }
                survivors = true
                state = slot.stop ? .stopping : .running
                instance = worker.instance
            } else {
                if let slot = slots[r.name], slot.worker == nil {
                    guard users.isEmpty else { return .foreign }
                    survivors = true
                    state = .starting
                } else if !users.isEmpty {
                    // Open in a Terminal of its own. The others can run.
                    state = .elsewhere
                }
            }
            rows.append(.init(profile: r.name, generation: r.generation, enabled: r.autostart, state: state, instance: instance))
        }
        return .vacant(previous: previous, survivors: survivors, rows: rows)
    }

    static func occupants(_ r: AssistantRegistry.Record) throws -> [MemberLeases.Entry] {
        let users = try assistants(base: MachinePaths.sharedRoot(), components: ["members", r.name, r.generation])
        let root = AssistantProfile.extraDataRoot(r.name)
        for folder in [root.deletingLastPathComponent(), root] {
            var info = stat()
            if HostDir.followed(folder.path, &info) {
                guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { throw Failure.unavailable }
            } else if errno != ENOENT { throw Failure.unavailable }
        }
        switch UnleasedInstances.probe(root) {
        case .unknown: throw Failure.unavailable
        case .held:
            guard users.count == 1, let pid = UnleasedInstances.holderPid(root),
                  let sidecar = users.first?.sidecar, sidecar.pid == pid, sidecar.profile == r.name,
                  sidecar.processStartTime == ProcessIdentity.startTime(pid) else { throw Failure.unavailable }
        case .free: break
        }
        if ExtrasBoot.serviceOwns(r.name) { throw Failure.unavailable }
        return users
    }
}

extension ExtrasAPI {
    enum Primary: Equatable {
        case absent
        case hosted(MemberLease.Sidecar)
        case foreign

        static func current(_ parent: HostPeer.Parent) throws -> Primary {
            let base = UpgradeIntentStore.live.root
            let users = try ExtrasRunner.assistants(base: base, components: ["machine", "members"])
            switch UnleasedInstances.probe(base) {
            case .free:
                guard users.isEmpty else { throw Failure.busy }
                return .absent
            case .unknown: throw Failure.unavailable
            case .held:
                guard let pid = UnleasedInstances.holderPid(base), pid > 1,
                      users.count == 1, let member = users.first?.sidecar, member.pid == pid,
                      member.profile == AssistantProfile.defaultName,
                      member.processStartTime == ProcessIdentity.startTime(pid) else { throw Failure.unavailable }
                guard HostPeer.started(pid, by: parent) else { return .foreign }
                guard member.sessionKind == "daemon", !member.recovery, !member.coordinator,
                      UUID(uuidString: member.incarnation) != nil,
                      member.executable.utf8.elementsEqual(UpgradeService.executableURL.path.utf8),
                      let path = ProcessIdentity.executable(pid), path.utf8.elementsEqual(member.executable.utf8),
                      member.releaseSequence == ReleaseSequence.compiled else { throw Failure.unavailable }
                return .hosted(member)
            }
        }

        struct Launch: Equatable {
            let instance: String
            let image: Int
            let nonce: String
            let hasExtras: Bool
        }

        func corroborate(_ input: Input) throws {
            _ = try corroborate(input, responder: nil)
        }

        func corroborate(_ input: Input, responder: String?) throws -> Launch? {
            guard case .hosted(let member) = self else { return nil }
            let status = try OwnerSocket.request(["type": "host_status"], timeout: 3, expectedPID: member.pid)
            return try Self.evidence(status, input: input, member: member, responder: responder)
        }

        static func evidence(_ status: [String: Any], input: Input, member: MemberLease.Sidecar,
                             responder: String?) throws -> Launch? {
            func integer(_ value: Any?) -> Int? {
                HostUpdateRequest.integer(value) ? value as? Int : nil
            }
            func boolean(_ value: Any?) -> Bool? {
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
                return number.boolValue
            }
            guard status["type"] as? String == "host_status_result",
                  integer(status["pid"]) == Int(member.pid),
                  let root = status["data_root"] as? String, root.hasPrefix("/"),
                  URL(fileURLWithPath: root).resolvingSymlinksInPath().path.utf8.elementsEqual(input.root.utf8),
                  integer(status["intent_counter"]) == input.counter,
                  let owner = status["owner"] as? [String: Any], owner["kind"] as? String == "host",
                  let facts = status["assistants"] as? [String: Any], integer(facts["runner_api"]) == 1,
                  facts["main_generation"] as? String == input.main,
                  let updates = status["updates"] as? [String: Any],
                  let path = updates["executable"] as? String, path.utf8.elementsEqual(member.executable.utf8),
                  input.action.running != true || status["admission"] as? String == "open"
            else { throw Failure.unavailable }
            // Legacy callers without an image pin cannot use ordinary launch
            // evidence. Live dispatch always supplies its verified responder.
            guard let responder else {
                guard boolean(updates["managed"]) == true else { throw Failure.unavailable }
                return nil
            }
            guard integer(status["host_api"]) == HostContext.apiVersion, status["mode"] as? String == "full",
                  let admission = status["admission"] as? String, admission == "open" || admission == "closing",
                  status["version"] as? String == adaCLIVersion, integer(status["sequence"]) == adaCLIReleaseSequence,
                  let start = integer(status["start_time"]), start > 0, member.processStartTime.hasPrefix("mac:\(start)."),
                  let instance = status["instance_id"] as? String, HostContext.isInstanceID(instance),
                  let image = integer(status["image"]), image > 0,
                  let nonce = owner["nonce"] as? String, HostReport.identifier(nonce),
                  boolean(facts["registry"]) == true, let extras = boolean(facts["has_extras"]),
                  let launch = facts["runner_launch"] as? [String: Any],
                  launch["incarnation"] as? String == member.incarnation,
                  launch["cdhash"] as? String == responder else { throw Failure.unavailable }
            return Launch(instance: instance, image: image, nonce: nonce, hasExtras: extras)
        }
    }
}
