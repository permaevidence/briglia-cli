import BrigliaLink
import Dispatch
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Direct group only. All owner, registry, activity and status inputs below
/// are synthetic. Only the worker is allowed to wait on a test barrier.
enum HostContractDisplayActivity {
    private typealias Display = HostDisplayActivity
    private typealias Object = Display.Object
    private typealias Document = AssistantRegistry.Document
    private static let instance = "0123456789abcdef0123456789abcdef"
    private static let ids = ["default", "work", "a", "z", "lab", "music", "art", "books", "ninth"]
    private static let states: [DirectoryActivity.State] = [.working, .free, .off, .unknown, .working, .off, .free]

    private static func generation(_ index: Int) -> String {
        "abcdef01-2345-4678-9abc-00000000000\(index)"
    }

    private static func document(_ count: Int = 2) -> Document {
        let rows = (0..<count).map { i in
            var row = AssistantRegistry.newRecord(name: ids[i], displayName: i == 1 ? "Café" : "Private \(i)",
                                                  generation: generation(i))
            row.character = AssistantCharacter.allCases[i % 8].rawValue
            row.bot.current = "private-reservation"
            row.autostart = false
            return row
        }
        return Document(version: 1, records: rows, directory: .init(number: 31))
    }

    private static func owner(hosted: Bool = true, isDefault: Bool = true, full: Bool = true,
                              open: Bool = true, registered: Bool = true, nonce: String? = "launch") -> Display.Owner? {
        var state = HostContractLab.hostedState(instance: instance)
        state.nonce = nonce
        return Display.Owner(launch: (state, hosted), isDefault: isDefault, full: full, open: open,
                             registered: registered, pid: 123, root: "/synthetic")
    }

    private static var status: Object {
        let facts: Object = ["runner_api": 1, "registry": true, "has_extras": true, "supervisor": true,
                             "main_generation": generation(0)]
        return ["host_api": 1, "mode": "full", "admission": "open", "instance_id": instance,
                "image": 1, "pid": 123, "start_time": 456, "data_root": "/synthetic",
                "owner": ["kind": "host", "nonce": "launch", "tty": false] as Object,
                "assistants": facts, "activity": ["state": "working"],
                "future": [NSNull(), true, "private-status"] as [Any]]
    }

    private static func same(_ actual: Object, _ expected: Object) -> Bool {
        guard let a = try? JSONSerialization.data(withJSONObject: actual, options: [.sortedKeys]),
              let b = try? JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys]) else { return false }
        return a == b
    }

    private static func routed(_ literal: String?) -> Bool {
        let field = literal.map { ",\"display_activity_api\":" + $0 } ?? ""
        let line = "{\"type\":\"host_status\",\"ref\":\"abc\"\(field)}"
        guard let request = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? Object else { return false }
        return Display.requested(request)
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private let start = Display.Instant.now
        private var elapsed = Duration.zero
        private var alarm: Display.Action?
        private var deadline: Display.Instant?
        private var jobs = 0
        let finished = AsyncStream<Void>.makeStream()

        var runtime: Display.Runtime {
            Display.Runtime(now: { self.lock.withLock { self.start + self.elapsed } }, arm: { deadline, expire in
                self.lock.withLock {
                    self.deadline = deadline
                    self.alarm = expire
                }
                return { self.lock.withLock { self.alarm = nil } }
            }, submit: { job in
                self.lock.withLock { self.jobs += 1 }
                Display.Runtime.live.submit {
                    job()
                    self.finished.continuation.yield(())
                }
            })
        }

        func advance(_ amount: Duration, fire: Bool = false) {
            let callback = lock.withLock {
                elapsed += amount
                return alarm
            }
            if fire { callback?() }
        }

        var bounded: Bool { lock.withLock { deadline == start + .milliseconds(50) && alarm == nil && jobs == 1 } }
        var idle: Bool { lock.withLock { jobs == 0 && deadline == nil } }
    }

    private final class Pause: Sendable {
        let started = AsyncStream<Void>.makeStream()
        let resume = DispatchSemaphore(value: 0)

        func hold() {
            started.continuation.yield(())
            resume.wait()
        }
    }

    // Configuration is fixed before submission. Only the single worker
    // touches the counters and observations, inspected after completion.
    private final class Fixture: @unchecked Sendable {
        let clock = Clock()
        var initial = owner()
        var current = true
        var first: Document?
        var last: Document?
        var failRead = false
        var lease = true
        var retire = false
        var pause: Pause?
        var finishLate = false
        var statusDelay = Duration.zero
        var base = status
        var sessions = 0
        var replies = 0
        var reads = 0
        var checks = 0
        var observations: [String] = []
        var offMain = true

        init(_ value: Document? = document()) {
            first = value
            last = value
        }

        private var reader: Display.Reader {
            Display.Reader(registered: {
                self.offMain = self.offMain && !Thread.isMainThread
                self.checks += 1
                return self.lease && !(self.retire && self.checks > 1)
            }, read: {
                self.reads += 1
                if self.failRead { throw AssistantRegistry.RegistryError("private-error") }
                return self.reads == 1 ? self.first : self.last
            }, executable: { "/synthetic/program" }, activity: { identity, path in
                let index = self.observations.count
                self.observations.append([identity.profile, identity.generation, identity.main,
                                          identity.name, path].joined(separator: "|"))
                if index == 0 { self.pause?.hold() }
                if self.finishLate { self.clock.advance(.milliseconds(51)) }
                return states.indices.contains(index) ? states[index] : .unknown
            })
        }

        @MainActor func reply() async -> Object {
            await Display.reply(session: {
                self.sessions += 1
                guard let owner = self.initial else { return nil }
                return Display.Session(owner: owner, current: { self.current }, reader: self.reader)
            }, status: {
                self.replies += 1
                self.clock.advance(self.statusDelay)
                return self.base
            }, runtime: clock.runtime)
        }

        @MainActor func unchanged() async -> Bool {
            let result = await reply()
            return replies == 1 && same(result, base)
        }

        @MainActor func skipped() async -> Bool {
            let preserved = await unchanged()
            return preserved && clock.idle && observations.isEmpty && checks == 0 && reads == 0
        }
    }

    @MainActor
    static func run(_ log: HostCheckLog) async {
        let process = ProcessInfo.processInfo
        let home = process.environment["HOME"] ?? ""
        let isolated = adaCLIVersion.hasSuffix("-dev") && process.processName != "briglia"
            && HostContractRoutePicker.checkRoots(log) && AssistantProfile.isDefault && MemberEntry.current == nil
            && home.count > "/tmp/bhc-".count && !home.dropFirst("/tmp/bhc-".count).contains("/")
            && StoragePaths.configRoot.path == home + "/c/briglia" && StoragePaths.dataRoot.path == home + "/d/briglia"
            && (0...2).allSatisfy { fcntl(Int32($0), F_GETFD) >= 0 }
        log.check("DA01 private dev roots, unleased default and intact descriptors", isolated)
        guard isolated else { return }
        log.check("DA02 direct group only", !HostContractSelftest.groups.contains("display-activity"))
        log.check("DA03 missing opt-in takes original route", !routed(nil))
        log.check("DA04 strict integer one opts in", routed("1"))
        log.check("DA05 boolean does not opt in", !routed("true"))
        log.check("DA06 floating point does not opt in", !routed("1.0") && !routed("1e0"))
        log.check("DA07 string does not opt in", !routed("\"1\""))
        log.check("DA08 other versions and null do not opt in", !routed("0") && !routed("2") && !routed("null"))

        let simple = Fixture()
        let result = await simple.reply()
        let expected: Object = ["schema": 1, "main_generation": generation(0), "revision": 31,
                                "extras": [["id": "work", "generation": generation(1), "state": "working"]]]
        var complete = status
        complete["display_activity"] = expected
        log.check("DA09 exact additive reply and original fields", simple.replies == 1 && same(result, complete))
        let payload = result["display_activity"] as? Object ?? [:]
        let bytes = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        let text = String(decoding: bytes, as: UTF8.self)
        log.check("DA10 display contains no private or process details",
                  same(payload, expected) && !["Café", "Private", "private-", "synthetic", "launch", "pid", "start_time"]
                    .contains(where: { text.contains($0) }))
        log.check("DA11 one off-actor sample bracketed by registration and registry checks",
                  simple.offMain && simple.checks == 2 && simple.reads == 2 && simple.clock.bounded &&
                  simple.observations == ["work|\(generation(1))|\(generation(0))|Café|/synthetic/program"])

        var maximum = document(8)
        let main = maximum.records.removeFirst()
        maximum.records.insert(main, at: 4)
        let full = Fixture(maximum)
        let all = await full.reply()
        let extras = (all["display_activity"] as? Object)?["extras"] as? [[String: String]] ?? []
        let values = ["working", "free", "off", "unknown", "working", "off", "free"]
        let rows = (1...7).map { ["id": ids[$0], "generation": generation($0), "state": values[$0 - 1]] }
        log.check("DA12 seven extras in canonical order and all four states", extras == rows && full.observations.count == 7)
        log.check("DA13 running supervisor cannot replace unknown", extras.first { $0["id"] == "lab" }?["state"] == "unknown")
        var old = document()
        old.directory = nil
        for i in old.records.indices { old.records[i].character = nil }
        let legacy = Fixture(old)
        let projected = await legacy.reply()
        log.check("DA14 legacy assignment stays in memory",
                  (projected["display_activity"] as? Object)?["revision"] as? Int64 == 1 &&
                  legacy.first == old && legacy.last == old)

        func ineligible(_ value: Display.Owner?) async -> Bool {
            let fixture = Fixture()
            fixture.initial = value
            return await fixture.skipped()
        }
        log.check("DA15 unhosted owner", await ineligible(owner(hosted: false)))
        log.check("DA16 extra owner", await ineligible(owner(isDefault: false)))
        log.check("DA17 setup owner", await ineligible(owner(full: false)))
        log.check("DA18 admission closed", await ineligible(owner(open: false)))
        log.check("DA19 no registration", await ineligible(owner(registered: false)))
        log.check("DA20 absent launch nonce", await ineligible(owner(nonce: nil)))
        let missing = Fixture()
        missing.lease = false
        log.check("DA21 no current lease skips registry", await missing.unchanged() && missing.reads == 0)
        let retired = Fixture()
        retired.retire = true
        log.check("DA22 lease retires during sample", await retired.unchanged() && retired.checks == 2)
        let changed = Fixture()
        changed.current = false
        log.check("DA23 owner replaced before publication", await changed.unchanged() && changed.reads == 2)
        await registryChecks(log)
        await finalChecks(log)
        await schedulingChecks(log)
    }

    @MainActor private static func registryChecks(_ log: HostCheckLog) async {
        func invalid(_ change: (inout Document) -> Void) async -> Bool {
            var value = document()
            change(&value)
            let fixture = Fixture(value)
            return await fixture.unchanged() && fixture.observations.isEmpty
        }
        func changed(_ change: (inout Document) -> Void) async -> Bool {
            var value = document(3)
            let fixture = Fixture(value)
            change(&value)
            fixture.last = value
            return await fixture.unchanged() && fixture.reads == 2 && fixture.observations.count == 2
        }
        let unreadable = Fixture()
        unreadable.failRead = true
        log.check("DA24 read failure preserves status", await unreadable.unchanged() && unreadable.reads == 1)
        log.check("DA25 absent registry", await Fixture(nil).unchanged())
        log.check("DA26 default alone", await Fixture(document(1)).unchanged())
        log.check("DA27 too many members", await Fixture(document(9)).unchanged())
        log.check("DA28 invalid revision", await invalid { $0.directory?.number = 0 })
        log.check("DA29 inactive main", await invalid { $0.records[0].state = "removing" })
        log.check("DA30 provisional extra", await invalid { $0.records[1].addingOp = "pending" })
        log.check("DA31 noncanonical UUID", await invalid { $0.records[1].generation = generation(1).uppercased() })
        log.check("DA32 duplicate generation", await invalid { $0.records[1].generation = generation(0) })
        log.check("DA33 invalid profile", await invalid { $0.records[1].name = "all" })
        log.check("DA34 duplicate character", await invalid { $0.records[1].character = $0.records[0].character })
        log.check("DA35 changed revision", await changed { $0.directory?.number = 32 })
        log.check("DA36 reordered extras", await changed { $0.records.swapAt(1, 2) })
        log.check("DA37 replaced extra generation", await changed { $0.records[1].generation = generation(8) })
        log.check("DA38 replaced main generation", await changed { $0.records[0].generation = generation(8) })
        log.check("DA39 replaced ID", await changed { $0.records[1].name = "other" })
        log.check("DA40 changed UTF-8 spelling", await changed { $0.records[1].displayName = "Cafe\u{301}" })
        log.check("DA41 changed characters", await changed {
            let first = $0.records[1].character
            $0.records[1].character = $0.records[2].character
            $0.records[2].character = first
        })
        let removed = Fixture()
        removed.last = nil
        log.check("DA42 registry disappeared", await removed.unchanged() && removed.reads == 2)
    }

    @MainActor private static func finalChecks(_ log: HostCheckLog) async {
        func refused(_ key: String, _ value: Any?, in block: String? = nil) async -> Bool {
            let fixture = Fixture()
            if let block {
                var facts = fixture.base[block] as? Object ?? [:]
                facts[key] = value
                fixture.base[block] = facts
            } else {
                fixture.base[key] = value
            }
            return await fixture.unchanged() && fixture.reads == 2
        }
        log.check("DA43 closing status", await refused("admission", "closing"))
        log.check("DA44 setup status", await refused("mode", "setup"))
        log.check("DA45 different owner kind", await refused("kind", "supervised", in: "owner"))
        log.check("DA46 different launch", await refused("nonce", "other", in: "owner"))
        log.check("DA47 different instance", await refused("instance_id", String(repeating: "f", count: 32)))
        log.check("DA48 different image", await refused("image", 2))
        log.check("DA49 unknown process start", await refused("start_time", "not_known"))
        log.check("DA50 wrong data root", await refused("data_root", "/other"))
        log.check("DA51 missing assistants", await refused("assistants", nil))
        log.check("DA52 missing registry", await refused("registry", false, in: "assistants"))
        log.check("DA53 numeric registry", await refused("registry", 1, in: "assistants"))
        log.check("DA54 unknown extras", await refused("has_extras", "not_known", in: "assistants"))
        log.check("DA55 no extras", await refused("has_extras", false, in: "assistants"))
        log.check("DA56 replaced status generation", await refused("main_generation", generation(8), in: "assistants"))
        log.check("DA57 wrong runner API", await refused("runner_api", 2, in: "assistants"))
        log.check("DA58 boolean runner API", await refused("runner_api", true, in: "assistants"))
        log.check("DA59 floating runner API", await refused("runner_api", 1.0, in: "assistants"))
    }

    @MainActor private static func schedulingChecks(_ log: HostCheckLog) async {
        let early = Fixture()
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await early.skipped()
        }
        log.check("DA60 pre-cancelled request does no work", await cancelled.value && early.sessions == 0)
        let late = Fixture()
        late.finishLate = true
        log.check("DA61 slow worker loses even before timer callback", await late.unchanged() && late.reads == 1)
        let delayed = Fixture()
        delayed.statusDelay = .milliseconds(50)
        log.check("DA62 deadline rechecked after original status", await delayed.unchanged() && delayed.reads == 2)

        let timed = Fixture(document(3))
        let hold = Pause()
        timed.pause = hold
        var started = hold.started.stream.makeAsyncIterator()
        var finished = timed.clock.finished.stream.makeAsyncIterator()
        let pending = Task { @MainActor in await timed.unchanged() }
        _ = await started.next()
        let busy = Fixture()
        log.check("DA63 concurrent call skips owner and worker", await busy.skipped() && busy.sessions == 0)
        timed.clock.advance(.milliseconds(50), fire: true)
        log.check("DA64 independent timeout preserves original status", await pending.value && timed.clock.bounded)
        let blocked = Fixture()
        log.check("DA65 timeout cannot release a running worker", await blocked.skipped() && blocked.sessions == 0)
        hold.resume.signal()
        _ = await finished.next()
        log.check("DA66 late worker stops without retry or second reply",
                  timed.observations.count == 1 && timed.reads == 1 && timed.replies == 1)
        let next = await Fixture().reply()
        log.check("DA67 reuse after timeout", next["display_activity"] != nil)

        let active = Fixture(document(3))
        let barrier = Pause()
        active.pause = barrier
        var entered = barrier.started.stream.makeAsyncIterator()
        var returned = active.clock.finished.stream.makeAsyncIterator()
        let request = Task { @MainActor in await active.unchanged() }
        _ = await entered.next()
        request.cancel()
        log.check("DA68 cancellation completes independently", await request.value && active.clock.bounded)
        let waiting = Fixture()
        log.check("DA69 cancelled worker retains slot", await waiting.skipped() && waiting.sessions == 0)
        barrier.resume.signal()
        _ = await returned.next()
        log.check("DA70 cancelled worker drops its result", active.observations.count == 1 && active.replies == 1)
        let fresh = Fixture()
        let final = await fresh.reply()
        log.check("DA71 reuse after cancellation takes a fresh sample",
                  final["display_activity"] != nil && fresh.reads == 2 && fresh.clock.bounded)
    }
}
