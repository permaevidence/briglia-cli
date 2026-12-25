import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Direct group only. No installation, phone or registry files. DA05 writes
/// two synthetic settings files in the private roots and removes them.
enum HostContractDisplayRoster {
    private typealias Document = AssistantRegistry.Document
    private typealias Object = [String: Any]
    private enum Fault: Error { case fixture }
    private static let words = ["setup-api", "assistant-roster"]
    private static let ids = ["default", "z-last", "a", "0" + String(repeating: "-", count: 23),
                              "fox", "7", "bird", "kitten"]
    private static let names = ["Café", "???A", "Straße", "STRASSE", "Cafe\u{301}-work", "🍋", "東京", "Cat"]
    private static let characters = ["mango", "bree", "ginger", "verdi", "hugo", "domino", "tofu", "rigatoni"]

    @MainActor
    static func run(_ log: HostCheckLog) async {
        let process = ProcessInfo.processInfo
        let home = process.environment["HOME"] ?? ""
        let isolated = adaCLIVersion.hasSuffix("-dev") && process.processName != "briglia"
            && HostContractRoutePicker.checkRoots(log) && AssistantProfile.isDefault && MemberEntry.current == nil
            && home.count > "/tmp/bhc-".count && !home.dropFirst("/tmp/bhc-".count).contains("/")
            && StoragePaths.configRoot.path == home + "/c/briglia" && StoragePaths.dataRoot.path == home + "/d/briglia"
            && (0...2).allSatisfy { fcntl(Int32($0), F_GETFD) >= 0 }
        log.check("DR01 private dev roots, unleased default and intact descriptors", isolated)
        guard isolated else { return }
        log.check("DR02 direct group only", !HostContractSelftest.groups.contains("display-roster"))
        let completed = (try? await exercise(log)) != nil
        finish(log, completed)
    }

    private static func generation(_ index: Int) -> String {
        "00000000-0000-4000-8000-00000000000\(index + 1)"
    }

    private static func document(_ count: Int = 2) -> Document {
        let rows = (0..<count).map { i in
            var row = AssistantRegistry.newRecord(name: ids[i], displayName: names[i], generation: generation(i))
            row.character = characters[i]
            return row
        }
        return Document(version: 1, records: rows, directory: .init(number: 7))
    }

    private final class Fixture {
        var document: Document?
        var registration: String? = generation(0)
        var current = true
        var unreadable = false
        var retireOnSecondRead = false
        var registrations = 0
        var reads = 0
        var pauses = 0
        var ai: ([String]) -> [String: HostDisplayRoster.AI] = { _ in [:] }

        init(_ value: Document? = HostContractDisplayRoster.document()) { document = value }

        var query: HostDisplayRoster {
            HostDisplayRoster(isCurrent: { self.current }, registered: {
                self.registrations += 1
                return self.registration
            }, read: {
                self.reads += 1
                if self.unreadable { throw AssistantRegistry.RegistryError("private failure with Café") }
                if self.retireOnSecondRead && self.reads == 2 { self.current = false }
                return self.document
            }, ai: { self.ai($0) })
        }
    }

    // Both ends are private and nonblocking. Only small exchanges go through
    // the pipe. A leaked writer, oversized response or short write fails.
    private final class Channel {
        let reader: Int32
        private(set) var writer: Int32

        init() throws {
            var pair: [Int32] = [-1, -1]
            guard pipe(&pair) == 0 else { throw Fault.fixture }
            for fd in pair {
                let flags = fcntl(fd, F_GETFL)
                guard fd > STDERR_FILENO, flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                    close(pair[0])
                    close(pair[1])
                    throw Fault.fixture
                }
            }
            reader = pair[0]
            writer = pair[1]
        }

        func end() {
            if writer >= 0 { close(writer); writer = -1 }
        }

        deinit {
            end()
            close(reader)
        }

        func drain() throws -> Data {
            end()
            var bytes = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = buffer.withUnsafeMutableBytes { read(reader, $0.baseAddress, $0.count) }
                if n < 0 && errno == EINTR { continue }
                guard n >= 0 else { throw Fault.fixture }
                if n == 0 { return bytes }
                bytes.append(contentsOf: buffer.prefix(n))
            }
        }
    }

    private struct Answer {
        let status: Int32?
        let bytes: Data

        func exactly(_ object: Object, exit: Int32 = 0) -> Bool {
            var expected = object
            if let hash = ResponderIdentity.cdhash { expected["responder_cdhash"] = hash }
            guard var line = try? JSONSerialization.data(withJSONObject: expected,
                                                          options: [.sortedKeys, .withoutEscapingSlashes])
            else { return false }
            line.append(10)
            return status == exit && bytes == line && bytes.count <= 16_384
        }

        func refused(exit: Int32 = 0) -> Bool {
            exactly(["schema": 1, "ok": false, "error": ["code": "unavailable",
                                                          "message": "Assistant roster unavailable."]], exit: exit)
        }
    }

    private enum Descriptor { case normal, invalid, writer, noOutput, readOnlyOutput }

    private static func exchange(_ fixture: Fixture, verb: String = "assistant-roster", extra: [String] = [],
                                 argv: [String]? = nil, fd: Descriptor = .normal, dispatch: Bool = false,
                                 forced: Bool = false, pause: @escaping (Fixture) -> Void = { _ in }) async throws -> Answer {
        let command = try SetupAPI.parse([verb] + extra)
        let source = try Channel(), sink = try Channel()
        let marker = Data("unread".utf8)
        let flags = fcntl(source.reader, F_GETFL), descriptor = fcntl(source.reader, F_GETFD)
        guard flags >= 0, descriptor >= 0,
              marker.withUnsafeBytes({ write(source.writer, $0.baseAddress, $0.count) }) == marker.count
        else { throw Fault.fixture }
        source.end()
        let input = fd == .invalid ? -1 : (fd == .writer ? sink.writer : source.reader)
        let saved = SetupAPI.saveOutput(fd == .noOutput ? -1 : (fd == .readOnlyOutput ? sink.reader : sink.writer))
        let gate = SessionExitGate()
        let status: Int32?
        do {
            defer { if saved >= 0 { close(saved) } }
            guard fd == .noOutput ? saved == -1 : saved > 2 && fcntl(saved, F_GETFD) == FD_CLOEXEC
            else { throw Fault.fixture }
            let answer = SetupAPI.ProtectedAnswer(output: saved, gate: gate, flush: {
                if forced { gate.watcherForces(grace: 0) }
            }, pause: {
                fixture.pauses += 1
                pause(fixture)
            })
            let arguments = argv ?? ["setup-api", verb] + extra
            if dispatch {
                // This selftest has no member lease. Even a matching injected
                // generation must fail before any access to the live reader.
                let calls = LockedCounter()
                status = await command.dispatch(originalArguments: arguments, input: input, answer: answer,
                                                registration: { calls.increment(); return generation(0) })
                guard calls.value == 0 else { throw Fault.fixture }
            } else {
                status = fixture.query.handle(command, arguments: arguments, input: input, answer: answer)
            }
        }
        guard gate.waitAnswered(seconds: 0) == !forced, fcntl(source.reader, F_GETFL) == flags,
              fcntl(source.reader, F_GETFD) == descriptor, try source.drain() == marker else { throw Fault.fixture }
        return try Answer(status: status, bytes: sink.drain())
    }

    private static func exercise(_ log: HostCheckLog) async throws {
        let parsed = try SetupAPI.parse(["assistant-roster"])
        log.check("DR03 default only and ordinary setup session admission",
                  HostDisplayRoster.matches(parsed, arguments: words, profile: "default")
                  && !HostDisplayRoster.matches(parsed, arguments: words, profile: "work")
                  && MemberEntry.classify(words) == .session(kind: "setup-api"))
        let noLease = try await exchange(Fixture(), dispatch: true)
        log.check("DR04 real dispatch refuses an unleased process", noLease.refused())
        let old = try await exchange(Fixture(), verb: "picker-read", dispatch: true)
        let message = "unknown verb 'picker-read' — expected status | probe | apply | service | migrate | packs.status | packs.ensure | packs.remove"
        let runner = try await exchange(Fixture(), verb: "extras-runner", extra: ["unexpected"], dispatch: true)
        log.check("DR05 old picker and runner transport refusals unchanged",
                  old.exactly(["schema": 2, "ok": false, "error": ["code": "transport", "message": message]], exit: 64)
                  && runner.exactly(["ok": false, "v": 1, "code": "invalid"], exit: 64))

        let untouched = Fixture()
        var strict = true
        let wrongArguments: [[String]] = [
            [], ["setup-api"], ["assistant-roster", "setup-api"], ["setup-api", "Assistant-roster"],
            ["setup-api", "--", "assistant-roster"], words + ["extra"], ["--profile", "default"] + words,
            ["--profile=default"] + words, ["--profile", "work"] + words, words + ["--profile", "default"]
        ]
        for argv in wrongArguments {
            let answer = try await exchange(untouched, argv: argv)
            if !answer.refused(exit: 64) { strict = false }
        }
        let other = try await exchange(untouched, verb: "status", argv: words)
        let extra = try await exchange(untouched, extra: ["extra"], argv: words)
        log.check("DR06 exact parsed verb and untouched two words before registration",
                  strict && other.refused(exit: 64) && extra.refused(exit: 64)
                  && untouched.registrations == 0 && untouched.reads == 0)
        let invalid = try await exchange(untouched, fd: .invalid)
        let writer = try await exchange(untouched, fd: .writer)
        let missing = try await exchange(untouched, fd: .noOutput)
        let readOnly = try await exchange(untouched, fd: .readOnlyOutput)
        log.check("DR07 failed stdio setup never reaches the registry",
                  invalid.refused(exit: 64) && writer.refused(exit: 64)
                  && missing.status == 64 && missing.bytes.isEmpty && readOnly.status == 64 && readOnly.bytes.isEmpty
                  && untouched.registrations == 0 && untouched.reads == 0)
        try await successes(log)
        validation(log)
        try await delivery(log)
        try await aiNames(log)
    }

    private static func aiNames(_ log: HostCheckLog) async throws {
        typealias AI = HostDisplayRoster.AI
        let fixture = Fixture()
        let plain = try await exchange(fixture)
        var rows = [["character": "mango", "generation": generation(0), "id": "default", "name_b64": "Q2Fmw6k="],
                    ["character": "bree", "generation": generation(1), "id": "z-last", "name_b64": "Pz8/QQ=="]]
        var asked: [[String]] = []
        fixture.ai = { ids in
            asked.append(ids)
            return ["default": AI(label: "Café Flash", effort: "high"), "gone": AI(label: "Other", effort: "low")]
        }
        rows[0]["ai_b64"] = "Q2Fmw6kgRmxhc2g="
        rows[0]["effort"] = "high"
        let named = try await exchange(fixture)
        log.check("DA01 a known AI is added to its own row only, and an unknown one leaves the row as before",
                  named.exactly(["schema": 1, "ok": true, "revision": 7, "members": rows])
                  && plain.exactly(["schema": 1, "ok": true, "revision": 7, "members": rows.map {
                      $0.filter { $0.key != "ai_b64" && $0.key != "effort" }
                  }]) && asked == [["default", "z-last"]])

        let changed = try await exchange(fixture, pause: { $0.ai = { _ in [:] } })
        log.check("DA02 an AI that changes or cannot be read during the answer does not withhold the list",
                  changed.exactly(["schema": 1, "ok": true, "revision": 7, "members": rows]))

        var large = document(8)
        for i in large.records.indices { large.records[i].displayName = "\(i)x" + String(repeating: "\u{301}", count: 511) }
        let longest = String(repeating: "m", count: 200)
        let full = try HostDisplayRoster.Projection(large, generation: generation(0), ai: { ids in
            Dictionary(uniqueKeysWithValues: ids.map { ($0, AI(label: longest, effort: "minimal")) })
        })
        let odd = try HostDisplayRoster.Projection(document(4), generation: generation(0), ai: { _ in
            ["default": AI(label: longest + "m", effort: "high"), "z-last": AI(label: "", effort: "high"),
             "a": AI(label: "Model", effort: "Très haut")]
        })
        let shown = full.payload["members"] as? [[String: String]] ?? []
        let kept = odd.payload["members"] as? [[String: String]] ?? []
        log.check("DA03 eight longest names and AIs fit, and an unusable label or effort is left out alone",
                  shown.count == 8 && shown.allSatisfy { $0["ai_b64"] != nil && $0["effort"] == "minimal" }
                  && kept.count == 4 && kept.map { $0["ai_b64"] } == [nil, nil, "TW9kZWw=", nil]
                  && kept.allSatisfy { $0["effort"] == nil })

        // The first assistant and Work share the computer's key, not the model.
        var main = [ProviderProfiles.activeProfileKey: "openrouter", KeychainHelper.llmProviderKey: "openrouter",
                    KeychainHelper.openRouterApiKeyKey: "fixture-key",
                    KeychainHelper.openRouterModelKey: "deepseek/deepseek-v4.1-flash-1214"]
        let implicit = RoutePicker.running(main)
        main[KeychainHelper.openRouterReasoningEffortKey] = "low"
        var other = main
        other[KeychainHelper.openRouterModelKey] = "deepseek/deepseek-v4.1-flash-1017"
        other[KeychainHelper.openRouterReasoningEffortKey] = "medium"
        var keyless = main
        keyless[KeychainHelper.openRouterApiKeyKey] = nil
        log.check("DA04 model and effort in the menu's words, and nothing for an incomplete provider",
                  implicit == AI(label: "DeepSeek V4.1 Flash 1214", effort: "high")
                  && RoutePicker.running(main) == AI(label: "DeepSeek V4.1 Flash 1214", effort: "low")
                  && RoutePicker.running(keyless) == nil && RoutePicker.running([:]) == nil)

        let fm = FileManager.default
        let roots = [ProviderAccounts.mainRoot, AssistantProfile.extraConfigRoot("work")]
        let files = roots.map { $0.appendingPathComponent("secrets.json") }
        guard files.allSatisfy({ !fm.fileExists(atPath: $0.path) }) else { throw Fault.fixture }
        defer { for file in files { try? fm.removeItem(at: file) } }
        let raw = [main, try ProviderAccounts.compact(other, main: ProviderAccounts.mainSettings(main))]
        for (index, store) in raw.enumerated() {
            try fm.createDirectory(at: roots[index], withIntermediateDirectories: true)
            try JSONEncoder().encode(store).write(to: files[index])
        }
        let before = try files.map { try Data(contentsOf: $0) }
        let read = ProviderAccounts.stores(["default", "work", "absent"]).compactMapValues(RoutePicker.running)
        let after = try files.map { try Data(contentsOf: $0) }
        log.check("DA05 each assistant's own saved AI is read, one without settings is left out, and nothing is written",
                  read == ["default": AI(label: "DeepSeek V4.1 Flash 1214", effort: "low"),
                           "work": AI(label: "DeepSeek V4.1 Flash 1017", effort: "medium")]
                  && raw[1][KeychainHelper.openRouterApiKeyKey] == nil && after == before)
    }

    private static func successes(_ log: HostCheckLog) async throws {
        var two = document()
        two.records.swapAt(0, 1)
        let fixture = Fixture(two)
        let pair = try await exchange(fixture)
        let expected = [["character": "mango", "generation": generation(0), "id": "default", "name_b64": "Q2Fmw6k="],
                        ["character": "bree", "generation": generation(1), "id": "z-last", "name_b64": "Pz8/QQ=="]]
        log.check("DR08 two unpaired members main first with exact padded Base64 and unescaped slash",
                  pair.exactly(["schema": 1, "ok": true, "revision": 7, "members": expected])
                  && fixture.reads == 2 && fixture.pauses == 1 && fixture.document == two)

        var eight = document(8)
        let main = eight.records.removeFirst()
        eight.records.append(main)
        eight.directory?.number = 9_007_199_254_740_991
        let full = try await exchange(Fixture(eight))
        let rows = (0..<8).map { i in
            ["character": characters[i], "generation": generation(i), "id": ids[i],
             "name_b64": Data(names[i].utf8).base64EncodedString()]
        }
        log.check("DR09 eight distinct characters in registry order with maximum revision and ID",
                  full.exactly(["schema": 1, "ok": true, "revision": 9_007_199_254_740_991, "members": rows]))

        var legacy = document(2)
        legacy.directory = nil
        legacy.records[0].character = nil
        legacy.records[1].character = nil
        legacy.records.swapAt(0, 1)
        var assigned = expected
        assigned[0]["character"] = "bree"
        assigned[1]["character"] = "ginger"
        let original = Fixture(legacy)
        let old = try await exchange(original)
        log.check("DR10 legacy registry gets in-memory assignments only",
                  old.exactly(["schema": 1, "ok": true, "revision": 1, "members": assigned]) && original.document == legacy)

        var single = document(1)
        single.records[0].displayName = String(repeating: "A", count: 40)
        var one = expected[0]
        one["name_b64"] = Data(single.records[0].displayName.utf8).base64EncodedString()
        let only = try await exchange(Fixture(single))
        log.check("DR11 registered single member with forty characters",
                  only.exactly(["schema": 1, "ok": true, "revision": 7, "members": [one]]))

        var large = document(8)
        var maximum = rows
        for i in large.records.indices {
            let name = "\(i)x" + String(repeating: "\u{301}", count: 511)
            large.records[i].displayName = name
            maximum[i]["name_b64"] = Data(name.utf8).base64EncodedString()
        }
        let projection = try HostDisplayRoster.Projection(large, generation: generation(0))
        let body: Object = ["schema": 1, "ok": true, "revision": 7, "members": maximum]
        let bytes = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        log.check("DR12 eight 1024-byte names fit including maximum responder and LF",
                  large.records.allSatisfy { $0.displayName.utf8.count == 1024 } && projection.bytes == bytes
                  && bytes.count + 64 <= 16_384 && HostDisplayRoster.maximumBytes == 16_384)
        single.records[0].displayName = large.records[0].displayName
        one["name_b64"] = maximum[0]["name_b64"]
        let limit = try await exchange(Fixture(single))
        log.check("DR13 maximum UTF8 name round trips through protected emission",
                  limit.exactly(["schema": 1, "ok": true, "revision": 7, "members": [one]]))
    }

    private static func validation(_ log: HostCheckLog) {
        func rejects(_ edit: (inout Document) -> Void) -> Bool {
            var value = document(3)
            edit(&value)
            return (try? HostDisplayRoster.Projection(value, generation: generation(0))) == nil
        }
        let overflow = rejects { value in
            value = document(8)
            value.records.append(AssistantRegistry.newRecord(name: "nine", displayName: "Nine", generation: generation(8)))
        }
        log.check("DR14 bad version, empty and oversized registries",
                  rejects { $0.version = 2 } && rejects { $0.records.removeAll() } && overflow)
        log.check("DR15 missing or duplicate main and duplicate extra",
                  rejects { $0.records[0].name = "other" } && rejects { $0.records[1].name = "default" }
                  && rejects { $0.records[2].name = "z-last" })
        let badIDs = ["", "all", "shared", "profiles", "-a", "A", "é", "a_b", "a.b", "a ", "a\n",
                      String(repeating: "a", count: 25)]
        log.check("DR16 reserved, non-ASCII and malformed IDs",
                  badIDs.allSatisfy { id in rejects { $0.records[1].name = id } })
        let badGenerations = ["", "unknown", generation(1) + "0", "00000000000040008000000000000002",
                              "00000000-0000-4000-8000-00000000000A", "00000000-0000-4000-8000-00000000000g"]
        log.check("DR17 malformed, uppercase and duplicate generations",
                  badGenerations.allSatisfy { id in rejects { $0.records[1].generation = id } }
                  && rejects { $0.records[2].generation = generation(1) })
        log.check("DR18 unknown, wrong-case, duplicate and absent characters",
                  rejects { $0.records[2].character = "other" } && rejects { $0.records[2].character = "Ginger" }
                  && rejects { $0.records[2].character = "bree" } && rejects { $0.records[2].character = nil })
        log.check("DR19 partial legacy assignments and damaged revisions",
                  rejects { $0.directory = nil } && rejects { $0.directory?.digest = "bad" }
                  && rejects { $0.directory?.number = 0 } && rejects { $0.directory?.number = -1 }
                  && rejects { $0.directory?.number = 9_007_199_254_740_992 })
        let badNames = ["", " ", " padded", "padded ", "\u{a0}start", "end\n", "a\u{0}b", "a\tb", "a\rb",
                        "a\u{85}b", "a\u{2028}b", "a\u{2029}b", "a\u{200e}b", "CoNfIrM"]
        log.check("DR20 empty, trimmed, control, newline and reserved names",
                  badNames.allSatisfy { name in rejects { $0.records[1].displayName = name } })
        let over = "x" + String(repeating: "\u{301}", count: 512)
        log.check("DR21 forty-one characters or 1025 UTF8 bytes",
                  rejects { $0.records[1].displayName = String(repeating: "a", count: 41) }
                  && over.utf8.count == 1025 && rejects { $0.records[1].displayName = over })
        log.check("DR22 repeated, lowercased and canonically equivalent names",
                  rejects { $0.records[1].displayName = "Café" } && rejects { $0.records[1].displayName = "CAFÉ" }
                  && rejects { $0.records[1].displayName = "CAFE\u{301}" })
        log.check("DR23 provisional, retiring or ambiguous members invalidate all rows",
                  rejects { $0.records[0].state = "adding" } && rejects { $0.records[2].state = "removing" }
                  && rejects { $0.records[1].state = "unknown" } && rejects { $0.records[1].addingOp = "pending" }
                  && rejects { $0.records[0].removingOp = "pending" })
    }

    private static func delivery(_ log: HostCheckLog) async throws {
        let absent = Fixture()
        absent.registration = nil
        let unregistered = try await exchange(absent)
        let retired = Fixture()
        retired.current = false
        let inactive = try await exchange(retired)
        log.check("DR24 absent registration or retired session prevents the first read",
                  unregistered.refused() && absent.reads == 0 && inactive.refused() && retired.reads == 0)
        let wrong = Fixture()
        wrong.registration = generation(1)
        let stale = try await exchange(wrong)
        let missing = try await exchange(Fixture(nil))
        let broken = Fixture()
        broken.unreadable = true
        let failed = try await exchange(broken)
        log.check("DR25 stale main, absent registry or reader error gives only the fixed refusal",
                  stale.refused() && missing.refused() && failed.refused())
        var damaged = document(8)
        damaged.records[7].displayName = "confirm"
        let partial = try await exchange(Fixture(damaged))
        log.check("DR26 invalid final member leaks no earlier names", partial.refused())

        func withheld(_ change: @escaping (Fixture) -> Void) async throws -> Bool {
            let fixture = Fixture(document(3))
            let answer = try await exchange(fixture, pause: change)
            return fixture.pauses == 1 && fixture.reads > 0 && answer.refused()
        }
        log.check("DR27 registration lost during the answer pause", try await withheld { $0.registration = nil })
        log.check("DR28 replacement registration during the answer pause", try await withheld { $0.registration = generation(3) })
        log.check("DR29 session retired during the answer pause", try await withheld { $0.current = false })
        let gone = try await withheld { $0.document = nil }
        let error = try await withheld { $0.unreadable = true }
        log.check("DR30 registry disappears or fails on re-read", gone && error)
        log.check("DR31 revision alone changes", try await withheld { $0.document?.directory?.number = 8 })
        log.check("DR32 main generation changes", try await withheld { $0.document?.records[0].generation = generation(3) })
        log.check("DR33 extra generation changes", try await withheld { $0.document?.records[1].generation = generation(3) })
        log.check("DR34 two extras change order", try await withheld { $0.document?.records.swapAt(1, 2) })
        log.check("DR35 extra ID changes", try await withheld { $0.document?.records[1].name = "renamed" })
        log.check("DR36 character changes", try await withheld { $0.document?.records[1].character = "tofu" })
        log.check("DR37 display name changes", try await withheld { $0.document?.records[1].displayName = "Renamed" })
        let spelling = "Cafe\u{301}"
        let changed = try await withheld { $0.document?.records[0].displayName = spelling }
        log.check("DR38 canonically equivalent rename changes the emitted bytes",
                  names[0] == spelling && !names[0].utf8.elementsEqual(spelling.utf8) && changed)
        let removing = try await withheld { $0.document?.records[2].removingOp = "pending" }
        let removed = try await withheld { _ = $0.document?.records.removeLast() }
        log.check("DR39 pending removal or smaller roster withholds all names", removing && removed)
        let last = Fixture()
        last.retireOnSecondRead = true
        let late = try await exchange(last)
        log.check("DR40 retirement during the final read withholds the answer", last.reads == 2 && late.refused())
        let stopping = Fixture()
        let silent = try await exchange(stopping, forced: true)
        log.check("DR41 forced shutdown before beginAnswer writes nothing",
                  stopping.reads == 1 && stopping.pauses == 0 && silent.status == nil && silent.bytes.isEmpty)
    }

    private static func finish(_ log: HostCheckLog, _ completed: Bool) {
        log.check("DR42 exchanges finished with gate status, untouched stdin, original flags and EOF", completed)
    }
}
