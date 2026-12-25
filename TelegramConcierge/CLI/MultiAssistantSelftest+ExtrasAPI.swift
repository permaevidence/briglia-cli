import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension ProfileHarness {
    private typealias API = ExtrasAPI
    private typealias Runner = ExtrasRunner

    func extrasAPISection() {
        do {
            try runnerWire()
            try runnerEvidence()
            try runnerPrimary()
            try runnerOperations()
        } catch { check("runner API fixture completed", false, "\(error)") }
    }

    private func runnerWire() throws {
        let owner = String(repeating: "a", count: 32)
        let id = String(repeating: "b", count: 32)
        let instance = String(repeating: "c", count: 32)
        let uuid = "00000000-0000-0000-0000-000000000001"
        let base = #""v":1,"request_id":"\#(id)","owner":"\#(owner)","main_generation":"\#(uuid)","counter":3,"data_root":"/a""#
        let target = #","instance":"\#(instance)""#
        let retry = #","profile":"work","generation":"\#(uuid)""#
        let raw = "{\(base),\"action\":\"status\"}"
        var calls = 0
        func reply(_ text: String, isDefault: Bool = true) -> (payload: [String: Any], exit: Int32) {
            API.handle(Data(text.utf8), isDefault: isDefault) { input in
                calls += 1
                guard input.owner == owner else { throw Runner.Failure.stale }
                return .init(state: .running, instance: instance,
                             children: [.init(profile: "work", generation: uuid, enabled: true, state: .parked, instance: nil)])
            }
        }
        for (action, suffix) in [("status", ""), ("status", target), ("start", ""), ("stop", target),
                                 ("retry", target + retry), ("drain", "")] {
            let response = reply("{\(base),\"action\":\"\(action)\"\(suffix)}")
            let json = response.payload
            let bytes = try JSONSerialization.data(withJSONObject: json)
            check("runner API: exact \(action) response and private capability", response.exit == 0
                  && json["ok"] as? Bool == true && json["v"] as? Int == 1 && json["request_id"] as? String == id
                  && json["main_generation"] as? String == uuid && json["counter"] as? Int == 3
                  && json["state"] as? String == "running" && json["instance"] as? String == instance
                  && (json["children"] as? [[String: Any]])?.first?["state"] as? String == "parked"
                  && !String(decoding: bytes, as: UTF8.self).contains(owner))
        }
        for text in ["", "[]", raw + raw, "{\(base),\"action\":\"stop\",\"action\":\"status\"}",
                     "{\(base),\"action\":\"status\",\"\\u006fwner\":\"x\"}"] {
            let answer = reply(text)
            check("runner API: malformed or duplicate document", answer.exit == 64 && answer.payload["code"] as? String == "invalid")
        }
        let invalid = [("start", target), ("stop", ""), ("retry", target), ("drain", target),
                       ("status", ",\"instance\":null"), ("retry", target + retry.replacingOccurrences(of: "work", with: "default")),
                       ("start", ",\"executable\":\"/bad\""), ("other", "")]
        for (action, suffix) in invalid {
            let answer = reply("{\(base),\"action\":\"\(action)\"\(suffix)}")
            check("runner API: refuses wrong shape for \(action)", answer.exit == 0 && answer.payload["code"] as? String == "invalid"
                  && answer.payload["request_id"] as? String == id)
        }
        for (from, to) in [(":1,", ":true,"), (":3,", ":3.0,"), (":3,", ":0,"), (owner, owner.uppercased()),
                           (id, owner), (uuid, "../default"), ("/a", "relative")] {
            let answer = reply(raw.replacingOccurrences(of: from, with: to))
            check("runner API: strict types and domains", answer.payload["code"] as? String == "invalid"
                  && answer.payload["request_id"] as? String != owner)
        }
        check("runner API: extra profile cannot dispatch", reply(raw, isDefault: false).payload["code"] as? String == "invalid" && calls == 6)
        for failure in [Runner.Failure.stale, .busy, .unavailable, .incomplete] {
            let answer = API.handle(Data(raw.utf8), isDefault: true) { _ in throw failure }
            check("runner API: structured \(failure.rawValue)", answer.exit == 0 && answer.payload["ok"] as? Bool == false
                  && answer.payload["request_id"] as? String == id && answer.payload["code"] as? String == failure.rawValue
                  && Set(answer.payload.keys) == ["v", "ok", "request_id", "code"])
        }
        let refused = run(["setup-api", "extras-runner"], stdin: raw)
        let json = try JSONSerialization.jsonObject(with: Data(refused.out.utf8)) as? [String: Any]
        check("runner API: ordinary parent cannot impersonate the starter", refused.status == 0
              && json?["code"] as? String == "unavailable" && !refused.out.contains(owner))
        let malformed = run(["setup-api", "extras-runner"], stdin: raw + raw)
        check("runner API: transport errors use real stdout and exit 64",
              malformed.status == 64 && malformed.out.contains("\"invalid\"") && !malformed.out.contains(owner))
        let ordinary = run(["setup-api", "discover"])
        let discovery = try JSONSerialization.jsonObject(with: Data(ordinary.out.utf8)) as? [String: Any]
        let facts = discovery?["assistants"] as? [String: Any]
        check("runner API: ordinary discovery remains compatible", ordinary.status == 0 && discovery?["ok"] as? Bool == true
              && facts?["registry"] != nil && facts?["supervisor"] != nil && facts?["runner_api"] as? Int == 1
              && facts?["owner"] == nil && discovery?["runner_api"] == nil)
    }

    private func runnerPrimary() throws {
        let main = UUID().uuidString
        func request(_ path: String) throws -> API.Input {
            try API.Input([
                "action": .string("start"), "v": .int(1), "request_id": .string(HostContext.newInstanceID()),
                "owner": .string(HostContext.newInstanceID()), "main_generation": .string(main),
                "counter": .int(4), "data_root": .string(path)
            ])
        }
        let input = try request(root.path)
        let member = MemberLease.Sidecar(role: "assistant", coordinator: false, recovery: false, pid: 3,
                                        processStartTime: "stamp", incarnation: "image", releaseSequence: 1,
                                        sessionKind: "daemon", profile: "default", executable: exe.path)
        let primary = API.Primary.hosted(member)
        let good: [String: Any] = [
            "type": "host_status_result", "pid": 3, "data_root": root.path, "intent_counter": 4,
            "owner": ["kind": "host"], "admission": "open",
            "assistants": ["runner_api": 1, "main_generation": main] as [String: Any],
            "updates": ["managed": true, "executable": exe.path] as [String: Any]
        ]
        let previous = OwnerSocket.transportForTesting
        defer { OwnerSocket.transportForTesting = previous }
        var response = good
        var queries = 0
        OwnerSocket.transportForTesting = { request in
            guard request.count == 1, request["type"] as? String == "host_status" else { throw Runner.Failure.invalid }
            queries += 1
            return response
        }
        try API.Primary.absent.corroborate(input)
        try primary.corroborate(input)
        check("runner API: a running main needs management evidence and receives only host_status", queries == 1)
        let link = root.appendingPathComponent("api-data-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        let through = try request(link.path)
        response["data_root"] = link.path
        check("runner API: the app and the running main may name the data folder by a link to it",
              through.root == input.root && (try? primary.corroborate(through)) != nil)
        let replacements: [String: Any] = ["pid": 4, "intent_counter": 5, "data_root": root.path + "/other",
                                           "owner": ["kind": "terminal_daemon"], "admission": "closing",
                                           "assistants": ["registry": true], "updates": ["managed": false]]
        for (field, bad) in replacements {
            response = good
            response[field] = bad
            check("runner API: stale or unsupported main \(field) fails closed", (try? primary.corroborate(input)) == nil)
        }
    }

    private func runnerEvidence() throws {
        let paths = AssistantRegistry.Paths(root: root.appendingPathComponent("api-evidence"))
        var main = AssistantRegistry.newRecord(name: "default", displayName: "Main")
        var work = AssistantRegistry.newRecord(name: "work", displayName: "Work")
        work.autostart = false
        func facts(_ presence: HostStored<Bool>) -> [String: Any] {
            var dict: [String: Any] = ["registry": true, "supervisor": "not_known"]
            Runner.addFacts(to: &dict, presence: presence, paths: paths)
            return dict
        }
        check("runner API: missing registry has no generation or side effects",
              facts(.value(false))["has_extras"] as? Bool == false && facts(.notKnown)["has_extras"] == nil
                && AssistantRegistry.presence(paths) == .absent)
        try PrivateStorage.ensureDirectory(paths.root)
        try AssistantRegistry.write(.init(version: 1, records: [main, work]), paths)
        let live = facts(.value(true))
        check("runner API: disabled extras count, legacy fields stay intact",
              live["registry"] as? Bool == true && live["supervisor"] as? String == "not_known"
                && live["main_generation"] as? String == main.generation && live["has_extras"] as? Bool == true)
        let dir = try Runner.directory(paths)
        let doc = try Runner.checkedRegistry(dir)
        let launch = Runner.Launch(owner: HostContext.newInstanceID(), mainGeneration: main.generation, drainOnly: true)
        let runner = HostContext.newInstanceID()
        let ticket = Runner.Ticket(scope: launch.scope, runner: runner, mainGeneration: main.generation,
                                   profile: work.name, generation: work.generation, id: HostContext.newInstanceID())
        var worker = Runner.Worker(pid: getpid(), start: ProcessIdentity.selfStartTime, instance: HostContext.newInstanceID(),
                                   lease: "lease", incarnation: "image")
        worker.proof = worker.signature(ticket.grant(launch))
        let liveEntry = MemberLeases.Entry(uuid: "lease", probe: .live, sidecar: nil)
        func observe(_ slot: Runner.Slot?, own: Bool = true, occupied: Bool = true, enrolled: Bool = true) throws -> API.Result {
            let other = Runner.Launch(owner: HostContext.newInstanceID(), mainGeneration: main.generation, drainOnly: true)
            return try Runner.vacancies(own ? launch : other, doc: doc, slots: slot.map { ["work": $0] } ?? [:],
                                        previous: nil, occupants: { _ in occupied ? [liveEntry] : [] },
                                        enrolled: { _, _ in enrolled }).result
        }
        let slot = Runner.Slot(ticket: ticket, worker: worker)
        let survivor = try observe(slot)
        check("runner API: worker without runner needs recovery, never Off",
              survivor.state == .unknown && survivor.instance == nil && survivor.children.first?.instance == worker.instance)
        let independent = try observe(nil)
        let foreign = try observe(slot, own: false)
        check("runner API: a foreign worker cannot be claimed", foreign.state == .foreign)
        check("runner API: an assistant open in its own Terminal is named, never claimed, and blocks no other",
              independent.state == .absent && independent.children.first?.state == .elsewhere
                && independent.children.first?.instance == nil)
        // A runner from Terminal that crashed, or a Mac that was restarted.
        let ended = Runner.Worker(pid: getpid(), start: "mac:1.0", instance: worker.instance, lease: "lease")
        let unread = Runner.Worker(pid: 1, start: ProcessIdentity.startTime(1) ?? "unread", instance: worker.instance)
        let left = try observe(.init(ticket: ticket, worker: ended), own: false, occupied: false)
        let unclaimed = try observe(.init(ticket: ticket), own: false, occupied: false)
        check("runner API: what an ended runner of another owner left behind does not block the next one",
              left.state == .absent && left.children.first?.state == .disabled && unclaimed.state == .absent)
        check("runner API: another owner's process that is not proven gone still blocks",
              try observe(.init(ticket: ticket, worker: unread), own: false, occupied: false).state == .foreign)
        let reopened = try observe(.init(ticket: ticket, worker: ended), own: false)
        check("runner API: an ended runner's entry does not claim the assistant that now runs in a Terminal",
              reopened.state == .absent && reopened.children.first?.state == .elsewhere)
        check("runner API: reservation without worker also requires recovery",
              try observe(.init(ticket: ticket), occupied: false).state == .unknown)
        // Terminal, the menu and the chat commands delete an assistant and
        // leave its entry. Then the runner ends without an Off.
        func leftover(_ name: String, _ process: Runner.Worker?, beside: Runner.Slot? = nil) throws -> Runner.Observation {
            let former = Runner.Ticket(scope: launch.scope, runner: runner, mainGeneration: main.generation, profile: name,
                                       generation: UUID().uuidString.lowercased(), id: HostContext.newInstanceID())
            let proof = process?.signature(former.grant(launch)) ?? ""
            var claimed = process
            claimed?.proof = proof
            var slots: Runner.Slots = [:]
            if let beside { slots[work.name] = beside }
            slots[name] = .init(ticket: former, worker: claimed)
            return try Runner.vacancies(launch, doc: doc, slots: slots, previous: nil,
                                        occupants: { _ in beside == nil ? [] : [liveEntry] }, enrolled: { _, _ in true })
        }
        func deleted(_ name: String, _ process: Runner.Worker?) throws -> API.Result { try leftover(name, process).result }
        let rest = [Runner.Row(profile: work.name, generation: work.generation, enabled: false, state: .disabled, instance: nil)]
        let late = try deleted("former", ended), never = try deleted("former", nil)
        check("runner API: a deleted assistant's entry does not keep the others off once its process is gone",
              late.state == .absent && late.children == rest && never.state == .absent && never.children == rest)
        check("runner API: a deleted assistant whose process may still run keeps the state unclear",
              try deleted("former", worker).state == .unknown)
        let again = try deleted(work.name, ended), unused = try deleted(work.name, nil)
        check("runner API: an entry of an earlier assistant with the same name is not taken for the new one",
              try again.state == .absent && again.children == rest && unused.state == .absent && unused.children == rest
                && deleted(work.name, worker).state == .unknown)
        check("runner API: a deleted assistant's entry does not hide one that goes on without its runner",
              try leftover("former", ended, beside: slot).result.children == survivor.children)
        // What the app gets then, and whether a runner is started: for all
        // of them, or only to end those that go on.
        enum Runs { case none, all, onlyToEnd }
        func asked(_ action: API.Action, beside: Runner.Slot? = nil) throws -> (state: API.State?, runs: Runs) {
            let input = try API.Input(["v": .int(1), "action": .string(action.rawValue), "owner": .string(launch.owner),
                                       "request_id": .string(HostContext.newInstanceID()), "main_generation": .string(main.generation),
                                       "counter": .int(1), "data_root": .string(root.path)])
            var runs = Runs.none
            let result = try? API.perform(input, dir: dir, launch: input.launch(nil), observe: {
                try leftover("former", ended, beside: beside)
            }, spawn: { request in
                runs = request.drainOnly ? .onlyToEnd : .all
                throw Runner.Failure.incomplete
            }, latest: { _ in throw Runner.Failure.incomplete }, send: { _, _ in }, shutdown: { _ in throw Runner.Failure.incomplete })
            return (result?.state, runs)
        }
        let look = try asked(.status), turnedOff = try asked(.drain), turnedOn = try asked(.start)
        let ending = try asked(.drain, beside: slot), takeover = try asked(.start, beside: slot)
        check("runner API: with a deleted assistant's entry left, Off is confirmed and On starts the others",
              look.state == .absent && look.runs == .none && turnedOff.state == .absent && turnedOff.runs == .none
                && turnedOn.runs == .all)
        check("runner API: an assistant that goes on without its runner gets a new one then, and Off still ends it",
              takeover.runs == .all && ending.runs == .onlyToEnd)
        worker = Runner.Worker(pid: worker.pid, start: worker.start, instance: HostContext.newInstanceID(),
                               lease: worker.lease, incarnation: worker.incarnation, proof: worker.proof)
        let forged = try observe(.init(ticket: ticket, worker: worker))
        let missing = try observe(slot, enrolled: false)
        check("runner API: substituted instance or missing live lease is inconclusive",
              forged.state == .unknown && missing.state == .unknown && forged.children.isEmpty && missing.children.isEmpty)
        let file = paths.root.appendingPathComponent(Runner.lockName)
        // The same disk can have another number after a restart of the Mac.
        guard case .acquired(let earlier) = UpgradeFiles.take(file), let number = Runner.namedLock(dir) else {
            throw Runner.Failure.unavailable
        }
        earlier.release()
        let solo = AssistantRegistry.Document(version: 1, records: [main])
        func restarted(_ process: Runner.Worker) throws -> API.State {
            let endpoint = Runner.Endpoint(scope: "earlier", instance: process.instance, pid: process.pid, start: process.start,
                                           device: number.device + 1, inode: number.inode + 1)
            try dir.replace(Runner.address, with: JSONEncoder().encode(endpoint))
            return try Runner.observe(launch, in: dir, doc: solo).result.state
        }
        let entry = Runner.Slot(ticket: .init(scope: "earlier", runner: runner, mainGeneration: main.generation, profile: work.name,
                                              generation: work.generation, id: ticket.id), worker: ended)
        try dir.replace(Runner.ledger, with: JSONEncoder().encode([work.name: entry]))
        check("runner API: a saved disk number that changed with a restart blocks nothing", try restarted(ended) == .absent)
        check("runner API: with another number, too, a runner that is not proven gone stays unclear",
              try restarted(unread) == .unknown)
        guard case .acquired(let lock) = UpgradeFiles.take(file) else { throw Runner.Failure.unavailable }
        defer { lock.release() }
        check("runner API: busy lock with Terminal evidence is foreign",
              try Runner.observe(launch, in: dir, doc: doc, scan: { true }).result.state == .foreign)
        check("runner API: a busy lock alone is unknown",
              try Runner.observe(launch, in: dir, doc: doc, scan: { nil }).result.state == .unknown)
        try FileManager.default.moveItem(at: file, to: paths.root.appendingPathComponent("former"))
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: paths.registry)
        check("runner API: a substituted lock cannot authorize fallback",
              try Runner.observe(launch, in: dir, doc: doc).result.state == .unknown)
        main.generation = work.generation
        try AssistantRegistry.write(.init(version: 1, records: [main, work]), paths)
        check("runner API: corrupt routing facts are withheld",
              facts(.value(true))["main_generation"] == nil && facts(.value(true))["has_extras"] == nil)

        let old = HostIntent.Record(desired: HostIntent.running, counter: 1, writer: "starter", at: 1)
        let off = HostIntent.Record(desired: HostIntent.stopped, counter: 2, writer: "cli", at: 2)
        let parsed = Runner.Admission.record(.value(try JSONEncoder().encode(off)))
        let duplicate = #"{"schema":1,"desired":"stopped","counter":2,"counter":1,"writer":"cli","at":2}"#
        check("runner API: only one valid stored intent can corroborate an operation",
              parsed == off && Runner.Admission.record(.value(Data(duplicate.utf8))) == nil
                && Runner.Admission.record(.notKnown) == nil && Runner.Admission.record(.absent) == nil)
        check("runner API: a late start fails on either changed intent or changed generation",
              Runner.Admission.matches(old, counter: 1, running: true)
                && !Runner.Admission.matches(off, counter: 1, running: true)
                && !Runner.Admission.matches(off, counter: 2, running: true)
                && !Runner.Admission.matches(old, counter: 2, running: true)
                && Runner.Admission.matches(off, counter: 2, running: false))
        let base = UpgradeIntentStore(root: root.appendingPathComponent("api-default"))
        let host = base.root.appendingPathComponent("host")
        try PrivateStorage.ensureDirectory(host)
        let intentLock = host.appendingPathComponent("intent.lock")
        func capture() throws -> Runner.Binding {
            try Runner.Binding.capture(generation: main.generation, counter: 1, base: base, paths: paths)
        }
        try PrivateStorage.writeAtomically(Data(), to: intentLock, mode: 0o600)
        let original = try capture()
        try FileManager.default.moveItem(at: intentLock, to: host.appendingPathComponent("former-lock"))
        try PrivateStorage.writeAtomically(Data(), to: intentLock, mode: 0o600)
        let replaced = try capture()
        check("runner API: replacing the host intent lock changes the authenticated scope",
              original.scope != replaced.scope && original.root == replaced.root)
        try FileManager.default.moveItem(at: host, to: base.root.appendingPathComponent("former-host"))
        try FileManager.default.createSymbolicLink(at: host, withDestinationURL: base.root.appendingPathComponent("former-host"))
        check("runner API: substituted host folder is unavailable", (try? capture()) == nil)
        defer { HostContext.setForTesting(nil) }
        func hosted(_ feature: String, inherited: Bool = false) -> Bool {
            let env = [HostContext.hostKey: "1", HostContext.featuresKey: feature, HostContext.inheritedKey: inherited ? "1" : "0"]
            HostContext.setForTesting(HostContext.read(environment: env, pid: 3, headless: true))
            return HostContext.managesExtras
        }
        check("runner API: only opted-in hosted first creation defers to the starter",
              !hosted("unified_updates") && !hosted("runner_v1", inherited: true) && hosted("unified_updates,runner_v1"))
    }
}

extension ProfileHarness {
    private func runnerOperations() throws {
        let paths = AssistantRegistry.Paths(root: root.appendingPathComponent("api-operations"))
        try PrivateStorage.ensureDirectory(paths.root)
        let dir = try Runner.directory(paths)
        let main = UUID().uuidString.lowercased()
        let owner = HostContext.newInstanceID()
        var work = AssistantRegistry.newRecord(name: "work", displayName: "Work")
        let child = Supervisor.Child(profile: work.name, display: work.displayName, logURL: root)
        child.generation = work.generation
        child.state = "parked"
        child.nextStart = nil
        let now = Date(timeIntervalSince1970: 42)
        var delivered: [String: Runner.Command] = [:]
        var observation = Runner.Observation.vacant(previous: nil, survivors: false, rows: [])
        var mode = false
        var launches = 0
        var stops = 0
        var leaves = 0
        var interrupted = false
        var late = false
        var uncertain = false
        var stopping = false
        let sibling = Runner.Row(profile: "up", generation: UUID().uuidString, enabled: true, state: .running,
                                 instance: HostContext.newInstanceID())
        func call(_ action: API.Action, id: String = HostContext.newInstanceID(), target: String? = nil,
                  generation: String? = nil, counter: Int = 1) throws -> API.Result {
            var fields: [String: StrictJSON.Value] = [
                "v": .int(1), "action": .string(action.rawValue), "owner": .string(owner), "request_id": .string(id),
                "main_generation": .string(main), "counter": .int(counter), "data_root": .string(root.path)
            ]
            if let target { fields["instance"] = .string(target) }
            if action == .retry {
                fields["profile"] = .string(work.name)
                fields["generation"] = .string(generation ?? work.generation)
            }
            let input = try API.Input(fields)
            let launch = input.launch(nil)
            return try API.perform(input, dir: dir, launch: launch, observe: { observation }, spawn: { request in
                guard !late else { throw Runner.Failure.stale }
                launches += 1
                mode = request.drainOnly
                let endpoint = Runner.Endpoint(scope: launch.scope, instance: HostContext.newInstanceID(), pid: 3,
                                               start: "stamp", device: 1, inode: 2, origin: request.origin)
                observation = .active(endpoint)
                return endpoint
            }, latest: { endpoint in
                guard !late else { throw Runner.Failure.stale }
                let row = Runner.Row(profile: work.name, generation: work.generation, enabled: work.autostart,
                                     state: Runner.State(rawValue: child.state) ?? .unknown, instance: nil)
                return .init(instance: endpoint.instance, mainGeneration: main, drainOnly: mode, stopping: stopping,
                             registryAvailable: true, children: [row, sibling])
            }, send: { _, command in
                if command.action == .retry {
                    try Supervisor.retry(command, record: work, child: child, delivered: &delivered, now: now)
                }
            }, leave: {
                leaves += 1
                observation = .independent(leaving: true)
            }, shutdown: { endpoint in
                stops += 1
                if interrupted { stopping = true; throw Runner.Failure.incomplete }
                observation = .vacant(previous: endpoint, survivors: uncertain, rows: [])
            })
        }
        func refused(_ code: Runner.Failure, _ body: () throws -> API.Result) -> Bool {
            do { _ = try body(); return false } catch { return (error as? Runner.Failure) == code }
        }
        check("runner API: absent before startup", try call(.status).state == .absent)
        late = true
        check("runner API: lost admission at launch", refused(.stale) { try call(.start) } && launches == 0)
        late = false
        observation = .foreign
        check("runner API: Terminal is left alone", try call(.start).state == .foreign && launches == 0)
        observation = .independent(leaving: false)
        check("runner API: our own runner is waited for, neither replaced nor stopped",
              try call(.start).state == .independent
                && refused(.incomplete) { try call(.stop, target: HostContext.newInstanceID()) }
                && launches == 0 && stops == 0 && leaves == 0)
        check("runner API: Off tells our own runner to end",
              try call(.drain).state == .leaving && leaves == 1 && launches == 0 && stops == 0)
        observation = .unknown
        check("runner API: no fallback on ambiguous evidence", try call(.start).state == .unknown && launches == 0)
        observation = .vacant(previous: nil, survivors: false, rows: [])
        let start = HostContext.newInstanceID()
        let first = try call(.start, id: start)
        guard let instance = first.instance, case .active(let endpoint) = observation else { throw Runner.Failure.unavailable }
        check("runner API: repeat start keeps one runner",
              try call(.start, id: start).instance == instance && launches == 1 && first.state == .running && !mode)
        check("runner API: id reuse across actions or counters is stale",
              refused(.stale) { try call(.status, id: start) } && refused(.stale) { try call(.start, id: start, counter: 2) })
        let wrong = HostContext.newInstanceID()
        check("runner API: status, stop and retry reject a substituted runner",
              refused(.stale) { try call(.status, target: wrong) }
                && refused(.stale) { try call(.stop, target: wrong) }
                && refused(.stale) { try call(.retry, target: wrong) } && stops == 0)
        check("runner API: drain cannot stop a normal active runner",
              refused(.stale) { try call(.drain) } && stops == 0)
        work.autostart = false
        check("runner API: disabled is never retryable", refused(.stale) { try call(.retry, target: instance) })
        work.autostart = true
        check("runner API: replacement generation is never retryable",
              refused(.stale) { try call(.retry, target: instance, generation: UUID().uuidString) })
        let retry = HostContext.newInstanceID()
        let restarted = try call(.retry, id: retry, target: instance)
        check("runner API: exact parked child retried, sibling and registry revision untouched",
              restarted.children.last == sibling && child.state == "waiting" && child.nextStart == now
                && delivered.count == 1 && work.startRevision == nil)
        check("runner API: healthy or waiting child cannot be retried",
              refused(.stale) { try call(.retry, target: instance) })
        child.state = "parked"
        child.nextStart = nil
        _ = try call(.retry, id: retry, target: instance)
        check("runner API: retry replay after another park is inert", child.nextStart == nil && delivered.count == 1)
        late = true
        check("runner API: status superseded during wait is discarded", refused(.stale) { try call(.status) })
        late = false
        interrupted = true
        let stop = HostContext.newInstanceID()
        check("runner API: interrupted stop stays incomplete",
              refused(.incomplete) { try call(.stop, id: stop, target: instance, counter: 2) })
        let waiting = try call(.status, target: instance)
        check("runner API: still-owned stopping state carries the instance",
              waiting.state == .stopping && waiting.instance == instance)
        interrupted = false
        uncertain = true
        check("runner API: shutdown reply with surviving worker is incomplete",
              refused(.incomplete) { try call(.stop, id: stop, target: instance, counter: 2) })
        check("runner API: no second path-only stop",
              refused(.incomplete) { try call(.stop, target: instance, counter: 2) } && stops == 2)
        check("runner API: recovery status is unknown", try call(.status).state == .unknown)
        uncertain = false
        interrupted = true
        let drain = HostContext.newInstanceID()
        check("runner API: interrupted recovery launches only a drain",
              refused(.incomplete) { try call(.drain, id: drain, counter: 2) } && launches == 2 && mode)
        interrupted = false
        let drained = try call(.drain, id: drain, counter: 2)
        check("runner API: verified drain retry has no active instance",
              drained.state == .stopped && drained.instance == nil && launches == 2 && stops == 4)
        check("runner API: repeat drain cannot create a new worker",
              try call(.drain, id: drain, counter: 2).state == .absent && launches == 2)
        observation = .vacant(previous: endpoint, survivors: false, rows: [])
        check("runner API: old start receipt cannot rearm after runner death",
              refused(.incomplete) { try call(.start, id: start) } && launches == 2)
        let files = try FileManager.default.contentsOfDirectory(at: paths.root, includingPropertiesForKeys: nil)
        check("runner API: receipts contain no owner capability", try files.allSatisfy {
            let bytes = try Data(contentsOf: $0)
            return !String(decoding: bytes, as: UTF8.self).contains(owner)
        })
    }
}
