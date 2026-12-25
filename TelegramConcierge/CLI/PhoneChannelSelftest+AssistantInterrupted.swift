import ArgumentParser
import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// What `phone-assistant-changes` leaves out: changes of Telegram, the menu
/// and Terminal, which keep no record; another assistant that gets a new
/// name before the next start; other files under the same names; an
/// assistant that has not run since version 0.2.86; and a file that can't be
/// deleted. Each process finds what the last one left, as after a crash.
extension PhoneChannelSelftest {
    static let assistantInterruptedGroup = "assistant-change-interrupted"

    static func reexecAssistantInterrupted() throws {
        try withCrashChain(assistantInterruptedGroup, code: "AX0", kills: Interruption.all.count)
    }

    /// All that lies where the private folders of the extras are, also what
    /// was moved aside.
    private static func extraFolders() -> Set<String> {
        var found = Set<String>()
        for folder in AssistantFolders.of("any") {
            found.formUnion((try? FileManager.default.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path)) ?? [])
        }
        return found
    }

    /// One process of the chain; the last one ends by itself.
    @MainActor static func assistantInterruptedStep(_ step: Int) async throws {
        BlobHTTP.networkGuard = true
        let log = TransportLog()
        do {
            let root = try assistantChangesRoot()
            let began = Int64(Date().timeIntervalSince1970)
            let start = try await startForChanges(first: step == 1)
            defer { start.lease.release() }
            MachineDirectory.begin()
            let lab = InterruptedLab(start.manager, start.access, start.owner, root.appendingPathComponent("changes-request"))
            let acts = Interruption.all
            let act = step <= acts.count ? acts[step - 1] : nil

            if step > 1, act?.settles != false {
                let last = acts[step - 2]
                let floor = try max(began, AssistantRegistry.read(.live)?.directory?.number ?? 1)
                lab.manager.settleAssistantChanges()
                var view: ComputerDirectory?
                let settled = await transportEventually(40) {
                    guard lab.manager.assistantsSettleTries == nil, let now = try? await lab.list() else { return false }
                    view = now
                    let extras = now.entries.dropFirst()
                    return extras.map(\.name) == last.names && extraFolders() == Set(extras.map(\.identity.id))
                }
                let old = view?.entries.first { $0.identity.id == "old" }
                let recorded = try last.recorded ? lab.savedIsApplied() : true
                var switched = settled
                for entry in view?.entries.dropFirst() ?? [] {
                    for on in [true, false] {
                        do { try AssistantControl.setAutostart(entry.identity.id, on, registryPaths: .live) } catch { switched = false }
                    }
                }
                let number = view?.revision ?? 0
                log.check("AX-K\(step - 1) \(last.title): the next start puts it in order, the list is complete and goes on, and On and Off work",
                          settled && recorded && switched && number >= floor && old?.identity.key == InterruptedLab.oldKey.publicKey,
                          "\(settled) \(recorded) \(switched) \(number >= floor) \(old?.identity.key != nil) "
                              + "\(view?.entries.map(\.name) ?? []) \(extraFolders().count)")
                guard log.counts.failed == 0 else { throw ExitCode(1) }
            }
            if let act {
                try await act.change(lab)
                // Those that are killed inside a change never get here.
                if !act.inside { die() }
                log.check("AX-K\(step) \(act.title): the process was killed there", false)
                throw ExitCode(1)
            }
            print("— \(assistantInterruptedGroup)")
            do { try await lab.afterwards(log) } catch { log.check("AX every step was possible", false, "\(error)") }
            AssistantFolders.eraseForTesting = nil
            lab.made.forEach(purgeAssistant)
            MemberEntry.current?.release()
            MemberEntry.setTestMember(nil)
            TestPrefsDomains.finalSweep()
        } catch let end as ExitCode {
            throw end
        } catch {
            log.check("AX-K\(step) every step was possible", false, "\(error)")
            throw ExitCode(1)
        }
        networkGuardCheck(log, assistantInterruptedGroup)
        if summary(log) != 0 { throw ExitCode(1) }
    }

    // Off the main actor, like the product's own changes.
    fileprivate static func changeInterrupted(_ op: AssistantOperation, _ owner: DirectoryObservations.Owner,
                                              _ access: AssistantLifecycle.Access,
                                              _ adjust: (inout AssistantLifecycle) -> Void) async throws -> AssistantLifecycle.Code {
        var service = try AssistantChanges.wait { try owner.prepare() }.lifecycle()
        adjust(&service)
        return try await service.apply(op, access: access).code
    }
}

/// What one process does last, and the other assistants that the next start
/// must find.
private struct Interruption {
    let title: String
    let names: [String]
    /// Killed inside the change; otherwise right after it.
    var inside = true
    /// False: this process changes something else before anything settles.
    var settles = true
    /// The change has a record, and took place.
    var recorded = false
    let change: @MainActor (InterruptedLab) async throws -> Void

    static let all: [Interruption] = [
        .init(title: "an assistant from version 0.2.86 that has not run since", names: ["Old"], inside: false) { lab in
            try await lab.create("old", "Old")
            try lab.asBefore()
        },
        .init(title: "killed after the entry of a new assistant, before its folders", names: ["Old"]) { lab in
            AssistantControl.afterProvisionalForTesting = { _ in PhoneChannelSelftest.die() }
            try await lab.create()
        },
        .init(title: "killed before a new assistant with folders is ready", names: ["Old"]) { lab in
            ProfileProvisioning.activateFaultForTesting = { PhoneChannelSelftest.die() }
            try await lab.create()
        },
        .init(title: "killed in a deletion, before its folders", names: ["Old"]) { lab in
            try await lab.create()
            try lab.keepFile()
            try lab.remove { PhoneChannelSelftest.die() }
        },
        .init(title: "killed in a deletion, before its folders, and another assistant got a new name before the next start",
              names: ["Older"], inside: false, settles: false) { lab in
            guard try lab.row("work")?.state == "removing" else { throw ChangeProblem("the deletion is not half done") }
            try lab.rename("Older")
        },
        .init(title: "killed between the two folders of a deletion, and the list comes from an older backup", names: ["Older"]) { lab in
            try await lab.create()
            try lab.remove {
                do {
                    try AssistantFolders.moveAside(AssistantFolders.of("work")[0])
                    try lab.number(5)
                } catch { return }
                PhoneChannelSelftest.die()
            }
        },
        .init(title: "killed after a new assistant was published for a phone", names: ["Older", "Work"], recorded: true) { lab in
            let view = try await lab.list()
            let free = AssistantCharacter.allCases.first { one in !view.entries.contains { $0.character == one } }
            guard let free else { throw ChangeProblem("no free character") }
            _ = try await lab.apply(.create(name: "Work", character: free, choice: nil), on: nil, saving: true) {
                $0.checkpoint = { if $0 == .afterPublication { PhoneChannelSelftest.die() } }
            }
        },
        .init(title: "killed after a new assistant was published for a phone, and another one got a new name before the next start, with a clock far ahead",
              names: ["Elder", "Work"], inside: false, settles: false, recorded: true) { lab in
            try lab.rename("Elder")
            try lab.number(1 << 51)
        },
        .init(title: "killed between the two folders of a deletion for a phone, and the second one is another folder now",
              names: ["Elder"], recorded: true) { lab in
            guard let work = try await lab.list().entries.first(where: { $0.name == "Work" }) else { throw ChangeProblem("no Work") }
            _ = try await lab.apply(.delete(confirmedName: "Work"), on: work.identity, saving: true) {
                $0.checkpoint = { point in
                    guard point == .afterFirstRoot else { return }
                    let files = FileManager.default
                    let left = AssistantFolders.of(work.identity.id)[1]
                    let copy = left.deletingLastPathComponent().appendingPathComponent("copy")
                    try files.copyItem(at: left, to: copy)
                    try files.removeItem(at: left)
                    try files.moveItem(at: copy, to: left)
                    PhoneChannelSelftest.die()
                }
            }
        },
    ]
}

@MainActor
private final class InterruptedLab {
    static let oldKey = try! LinkSecretKey(bytes: Array(repeating: 5, count: 32))
    let manager: ConversationManager
    let access: AssistantLifecycle.Access
    let owner: DirectoryObservations.Owner
    private(set) var made: Set<String> = ["old", "work"]
    private let saved: URL
    private var serial = 0

    init(_ manager: ConversationManager, _ access: AssistantLifecycle.Access, _ owner: DirectoryObservations.Owner, _ saved: URL) {
        self.manager = manager
        self.access = access
        self.owner = owner
        self.saved = saved
    }

    func list() async throws -> ComputerDirectory { try await PhoneChannelSelftest.listAssistants(owner) }
    func names() async throws -> [String] { try await list().entries.dropFirst().map(\.name) }
    func row(_ id: String) throws -> AssistantRegistry.Record? { try AssistantRegistry.read(.live)?.record(id) }
    func isGone(_ id: String) -> Bool { do { return try row(id) == nil } catch { return false } }

    private func registry(_ change: (inout AssistantRegistry.Document) throws -> Void) throws {
        try AssistantRegistry.withLock(.live) { doc in
            guard var now = doc else { throw ChangeProblem("there is no list") }
            try change(&now)
            doc = now
        }
    }

    // MARK: As Telegram, the menu and Terminal do it

    func create(_ id: String = "work", _ name: String = "Work") async throws {
        try await AssistantControl.create(.init(profile: id, displayName: name, homeFolder: LandingZone.defaultExtraHome(id)),
                                          autostart: false)
    }

    func remove(_ halfway: @escaping () -> Void = {}) throws {
        guard let row = try row("work") else { throw ChangeProblem("there is no Work") }
        var hooks = ProfileLifecycle.Hooks()
        hooks.afterPublish = halfway
        try ProfileLifecycle.remove(name: "work", confirmedGeneration: row.generation, hooks: hooks)
    }

    func rename(_ name: String) throws {
        _ = try AssistantName.set(name, mode: .offline, profile: "old", save: {
            try self.setting(KeychainHelper.assistantNameKey, $0)
        })
    }

    /// In the settings of the assistant from before.
    private func setting(_ key: String, _ value: String) throws {
        let folder = AssistantProfile.extraConfigRoot("old")
        var store = try ProviderAccounts.read(folder)
        store[key] = value
        try PhonePrivateFile.write(try JSONEncoder().encode(store), folder.appendingPathComponent("secrets.json"))
    }

    /// Version 0.2.86 knows no list number, characters or evidence. The
    /// assistant has a phone of its own.
    func asBefore() throws {
        try registry { doc in
            doc.directory = nil
            doc.lifecycle = nil
            for index in doc.records.indices { doc.records[index].character = nil }
        }
        try setting(KeychainHelper.phoneLinkKeyKey, LinkHex.encode(Self.oldKey.secretBytes()))
        for file in [AssistantRegistry.Paths.live.firstAssistant,
                     AssistantProfile.extraConfigRoot("old").appendingPathComponent(DirectoryIdentity.fileName)]
            where FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }

    func number(_ value: Int64) throws { try registry { $0.directory?.number = value } }

    private var ownFile: URL { LandingZone.defaultExtraHome("work").appendingPathComponent("mine.txt") }
    func keepFile() throws {
        try FileManager.default.createDirectory(at: ownFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "mine".write(to: ownFile, atomically: true, encoding: .utf8)
    }

    // MARK: As a phone does it

    /// `holding`: these locks are in use by somebody else all the time.
    func apply(_ action: AssistantOperation.Action, on target: AssistantIdentity?, saving: Bool = false, holding: [URL] = [],
               _ adjust: (inout AssistantLifecycle) -> Void = { _ in }) async throws -> AssistantLifecycle.Code {
        let view = try await list()
        serial += 1
        let op = try AssistantOperation(operationID: "change-\(serial)-\(UUID().uuidString.prefix(8).lowercased())",
                                        computer: access.computer, target: target ?? view.entries[0].identity,
                                        revision: view.revision, action: action)
        if saving { try op.request(id: "crash", pairing: 1).encoded().write(to: saved, atomically: true, encoding: .utf8) }
        if let target { made.insert(target.id) }
        let held = try holding.map { try PhonePrivateFile.lock($0) }
        defer { held.forEach { $0.release() } }
        return try await PhoneChannelSelftest.changeInterrupted(op, owner, access, adjust)
    }

    func savedIsApplied() throws -> Bool {
        let text = try String(contentsOf: saved, encoding: .utf8)
        let op = try AssistantOperation(request: ControlMessage(content: text), assistant: access.computer, pairing: 1)
        made.insert(op.target.id)
        return AssistantLifecycle.Journal.standing(op, caller: access.caller, computer: access.computer) == .closed(.applied)
    }

    // MARK: In the process that ends by itself

    /// It can't be stopped, and perhaps it was just looking at the list.
    private func suspended(_ log: TransportLog, _ home: AssistantIdentity) async throws {
        let program = try await SuspendedProgram(home)
        defer { program.end() }
        let before = try await list()
        for (title, locks) in [("", [URL]()), (" while it looked at the list", [AssistantRegistry.Paths.live.lock])] {
            let since = Date()
            let answer = try await apply(.delete(confirmedName: "Home"), on: home, holding: locks)
            let seconds = Date().timeIntervalSince(since)
            let after = try await list()
            log.check("AX9 an assistant that was suspended\(title) is not deleted: that is told soon, and nothing changed",
                      answer == .stopFailed && seconds < 4 && after.revision == before.revision
                        && after.entries.map(\.identity) == before.entries.map(\.identity), "\(answer.rawValue) after \(Int(seconds)) s")
        }
        let reader = try PhonePrivateFile.lock(AssistantRegistry.Paths.live.lock)
        var reason = ""
        do { try AssistantRegistry.withLock(.live, waitSeconds: 0) { _ in } } catch { reason = "\(error)" }
        reader.release()
        log.check("AX11 a change that has to wait for the list names the suspended assistant", reason.contains("‘Home’ is suspended"), reason)
        var named = false
        if case .failed(let why) = ProfileLifecycle.stop(name: home.id, wait: 1) { named = why.contains("‘Home’ is suspended") }
        program.goOn()
        await transportPause(0.5)
        log.check("AX10 turning it off names it, and leaves nothing that would end it later", named && program.isRunning,
                  "named \(named) running \(program.isRunning)")
    }

    func afterwards(_ log: TransportLog) async throws {
        let folders = AssistantFolders.of("work")
        func leftovers() -> Int {
            folders.reduce(0) { sum, folder in
                let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path)) ?? []
                return sum + names.filter { $0.hasPrefix(".deleted-") }.count
            }
        }
        func present() -> Int { folders.filter { FileManager.default.fileExists(atPath: $0.path) }.count }

        guard let last = try AssistantRegistry.read(.live)?.lifecycle else { throw ChangeProblem("no record of the last change") }
        try FileManager.default.removeItem(at: AssistantRegistry.Paths.live.machine
            .appendingPathComponent("assistant-operations").appendingPathComponent(last.slot + ".json"))
        let taken = try await list().entries.map(\.character)
        guard let free = AssistantCharacter.allCases.first(where: { !taken.contains($0) }) else { throw ChangeProblem("no free character") }
        let created = try await apply(.create(name: "Home", character: free, choice: nil), on: nil)
        let view = try await list()
        guard let home = view.entries.first(where: { $0.name == "Home" }) else {
            return log.check("AX1 a missing record of the last change stops no later one", false, created.rawValue)
        }
        made.insert(home.identity.id)
        log.check("AX1 a missing record of the last change stops no later one",
                  created == .applied && view.entries.dropFirst().map(\.name) == ["Elder", "Home"], created.rawValue)

        let refused = try await apply(.delete(confirmedName: "Home"), on: home.identity) {
            $0.stop = { _, _ in throw AssistantLifecycle.Refusal(.stopFailed) }
        }
        let same = try await list()
        log.check("AX2 a deletion that is refused leaves the list and its number as they were",
                  refused == .stopFailed && same.revision == view.revision && same.entries.map(\.identity) == view.entries.map(\.identity),
                  "\(refused.rawValue) \(same.revision - view.revision)")
        try await suspended(log, home.identity)

        try await create()
        guard let work = try row("work"), let elder = AssistantProfile.readMetadata("old") else { throw ChangeProblem("no Work") }
        var inside = elder
        let files = folders[1].appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        inside.homeFolder = files.path
        let page = AssistantProfile.metadataURL("old")
        try PhonePrivateFile.write(try AssistantProfile.encodeMetadata(inside), page)
        var kept = false
        do { _ = try AssistantControl.delete("work", generation: work.generation) } catch let refusal as AssistantControl.DeleteRefusal {
            if case .notDeleted = refusal { kept = true }
        }
        try PhonePrivateFile.write(try AssistantProfile.encodeMetadata(elder), page)
        let untouched = try row("work")
        log.check("AX3 an assistant is not deleted while another one has its files in there",
                  kept && present() == 2 && untouched?.state == "active", "\(kept) \(untouched?.state ?? "gone")")

        // A deletion from before a crash, and a program that still uses the
        // folder when it is asked for again.
        let gone = UUID().uuidString.lowercased()
        try registry { doc in
            guard let index = doc.index("work") else { throw ChangeProblem("no Work") }
            doc.records[index].state = "removing"
            doc.records[index].removingOp = gone
        }
        let running = try PhonePrivateFile.lock(folders[1].appendingPathComponent("instance.lock"), exclusive: true, create: true)
        defer { running.release() }
        var stopped = false
        do { try remove() } catch { stopped = true }
        let half = try row("work")
        log.check("AX4 a half deleted assistant that is still in use does not become active again",
                  stopped && present() == 2 && half?.state == "removing" && half?.removingOp == gone, "\(stopped) \(half?.state ?? "gone")")
        let look = await manager.settleOnce()
        log.check("AX4a and the log can say that something is still open, without a name",
                  !look.settled && look.obstacle?.isEmpty == false && look.obstacle?.localizedCaseInsensitiveContains("work") == false,
                  "\(look)")
        running.release()
        manager.settleAssistantChanges()
        let finished = await transportEventually(40) {
            self.isGone("work") && present() == 0 && leftovers() == 0 && self.manager.assistantsSettleTries == nil
        }
        log.check("AX5 its deletion is finished once nobody uses it", finished)

        AssistantFolders.eraseForTesting = { _ in throw ChangeProblem("a file that can't be deleted") }
        try await create()
        try remove()
        let without = try await names()
        let left = leftovers()
        try await create()
        let again = try await names()
        log.check("AX6 a file that can't be deleted keeps no assistant in the list and is not in the way of a new one",
                  without == ["Elder", "Home"] && left == 2 && again == ["Elder", "Home", "Work"] && present() == 2, "\(without) \(left) \(again)")
        AssistantFolders.eraseForTesting = nil
        manager.settleAssistantChanges()
        let cleared = await transportEventually(40) { leftovers() == 0 }
        let new = try row("work")
        log.check("AX7 the next start deletes it, and nothing of the new assistant",
                  cleared && present() == 2 && new?.state == "active" && AssistantProfile.readMetadata("work") != nil, "\(cleared)")

        guard let old = try await list().entries.first(where: { $0.name == "Elder" }) else { throw ChangeProblem("no Elder") }
        let deleted = try await apply(.delete(confirmedName: "Elder"), on: old.identity)
        let rest = try await names()
        let mine = try? String(contentsOf: ownFile, encoding: .utf8)
        log.check("AX8 the assistant that has not run since version 0.2.86 can be deleted, and the user's own files stay",
                  deleted == .applied && rest == ["Home", "Work"] && mine == "mine", "\(deleted.rawValue) \(rest) \(mine ?? "gone")")
    }
}

/// A program that has the lease of a running assistant and was suspended, as
/// with Ctrl-Z in its window.
@MainActor
private final class SuspendedProgram {
    private let program = Process()
    private let lease: ProfileFileLock
    private let files: [URL]
    var isRunning: Bool { program.isRunning }

    init(_ target: AssistantIdentity) async throws {
        let folder = MemberLeases.extraDirectory(target.id, generation: target.generation)
        try PrivateStorage.ensureDirectory(folder)
        let name = UUID().uuidString.lowercased()
        files = ["lock", "json"].map { folder.appendingPathComponent("\(name).\($0)") }
        guard case .acquired(let lock) = ProfileFileLock.take(files[0]) else { throw ChangeProblem("no lease") }
        lease = lock
        program.executableURL = URL(fileURLWithPath: "/bin/sleep")
        program.arguments = ["120"]
        try program.run()
        let pid = program.processIdentifier
        guard await transportEventually(30, { ProcessIdentity.executable(pid)?.hasSuffix("sleep") == true }),
              let start = ProcessIdentity.startTime(pid), let path = ProcessIdentity.executable(pid) else { throw ChangeProblem("no program") }
        let side = MemberLease.Sidecar(role: "assistant", coordinator: false, recovery: false, pid: pid, processStartTime: start,
                                       incarnation: name, releaseSequence: ReleaseSequence.compiled, sessionKind: "daemon",
                                       profile: target.id, executable: path)
        try JSONEncoder().encode(side).write(to: files[1])
        kill(pid, SIGSTOP)
        guard await transportEventually(30, { ProcessIdentity.suspended(pid) }) else { throw ChangeProblem("not suspended") }
    }

    func goOn() { kill(program.processIdentifier, SIGCONT) }

    func end() {
        if program.isRunning { kill(program.processIdentifier, SIGKILL) }
        lease.release()
        files.forEach { try? FileManager.default.removeItem(at: $0) }
    }
}
