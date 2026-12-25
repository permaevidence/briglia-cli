import BrigliaLink
import Foundation

/// Called only at the primary. No transport identifiers, command lines or
/// mutable "current request" state cross this boundary. All synchronous
/// resolvers must be fresh local reads, safe on a worker under registry.lock.
/// They must never take identity, registry or writer locks or hop to an actor.
struct AssistantLifecycle {
    typealias Registry = AssistantRegistry
    typealias Document = Registry.Document
    typealias Directory = MachineDirectory
    typealias Code = AssistantOperationResult.Code
    typealias Result = AssistantOperationResult

    enum Caller: Sendable {
        case phone(PhoneRequestContext)
        case local(installation: String, caller: String)

        func scope(_ computer: LinkPublicKey) throws -> [String] {
            switch self {
            case .phone(let context):
                guard context.validity.isValid, context.pairingGeneration > 0, context.wipeGeneration >= 0,
                      context.device != computer else { throw Refusal(.revoked) }
                return ["phone", context.device.hex, String(context.pairingGeneration), String(context.wipeGeneration)]
            case .local(let installation, let caller):
                guard !installation.isEmpty, !caller.isEmpty else { throw Refusal(.revoked) }
                return ["local", installation, caller]
            }
        }
    }

    struct Access: Sendable {
        let computer: LinkPublicKey
        let caller: Caller
        /// Corroborate the exact installation and starter, or the main
        /// signer, pairing, wipe and current membership, on every call.
        /// False means the right is gone. Throw a busy refusal when that
        /// could not be read just now.
        let authorized: @Sendable (Caller, LinkPublicKey) throws -> Bool

        func check() throws {
            _ = try caller.scope(computer)
            guard !Task.isCancelled, try authorized(caller, computer) else { throw Refusal(.revoked) }
            _ = try caller.scope(computer)
        }
    }

    struct Refusal: Error {
        let code: Code
        init(_ code: Code) { self.code = code }
    }

    /// The picker prepares a validated selection outside publication locks.
    /// Project only onto the matching main snapshot, without writing it.
    /// Account compaction and allow-listed child initialization still apply.
    struct Selection: Sendable {
        let snapshot: PickerSnapshot
        let listing: PickerHosts?
        let project: @Sendable ([String: String]) throws -> [String: String]
        let stillCurrent: @Sendable () throws -> Void
        // Picker plans also bind the AI attempt marker and the exact
        // child bindings produced by the independent provisioning read.
        var mainDigest: String? = nil
        var childDigest: String? = nil
    }

    typealias Choose = (AssistantOperation, Access) async throws -> Selection

    /// Where a change is, for the one line in the log when it does not take
    /// place. Fixed words only, never a name or a key.
    final class Trail: @unchecked Sendable {
        private let lock = NSLock()
        private var value = "start"
        private var cause = ""
        private var ended = false
        var step: String { lock.withLock { value } }
        /// Which kind of error it was: its type and case, never its text.
        var why: String { lock.withLock { cause } }
        func begin() { lock.withLock { value = "start"; cause = ""; ended = false } }
        func failed(_ error: Error) { lock.withLock { if !ended { cause = " (\(error._domain) \(error._code))" } } }
        func at(_ step: String) { lock.withLock { if !ended { value = step } } }
        /// The work failed here. What follows only tidies up.
        func end() { lock.withLock { ended = true } }
    }

    let trail = Trail()
    var directory = Directory()
    /// Must include every known key (offline too). Throw on failed probes.
    /// Creation availability incorporates installed host support and intent.
    let inputs: (Directory.Roster) throws -> Directory.Inputs
    var mainMirrored: ((String) throws -> Void)?
    var choose: Choose?
    var liveRename: OwnerRename?
    var stop: Stop = AssistantLifecycle.stopOwner
    var removal = ProfileLifecycle.Hooks()
    var reconcile: () -> Void = { ExtrasBoot.reconcile(created: true) }
    var home: (String) -> URL = LandingZone.defaultExtraHome
    var checkpoint: (Checkpoint) throws -> Void = { _ in }

    enum Checkpoint { case beforePublication, afterPublication, afterConfirmation, afterFirstRoot }
    struct Interrupted: Error {}

    func authorize(_ access: Access) throws {
        guard AssistantProfile.isDefault, SettingsCapture.current == nil, InstanceLease.verifiedLocalOwner,
              SoloPublication.admitted,
              directory.paths.registry == Registry.Paths.live.registry,
              directory.paths.machine == Registry.Paths.live.machine else { throw Refusal(.unavailable) }
        if Registry.exists() {
            guard let primary = MemberEntry.current, primary.sidecar.role == "assistant",
                  primary.sidecar.profile == AssistantProfile.defaultName, primary.verifiesCurrentProcess()
            else { throw Refusal(.busy) }
        }
        try access.check()
        switch directory.readMain() {
        case .value(let key) where key == access.computer: break
        case .unreadable: throw Refusal(.busy)
        default: throw Refusal(.stale)
        }
    }

    func current(_ access: Access) throws -> ComputerDirectory {
        let view = try directory.build(resolving: inputs)
        try authorize(access)
        guard view.computer == access.computer else { throw Refusal(.stale) }
        return view
    }

    /// Check the exact pre-mutation projection, including the digest for
    /// observations that can change without a registry write.
    func validate(_ op: AssistantOperation, _ access: Access, _ doc: Document) throws {
        try authorize(access)
        let roster = try Directory.roster(doc)
        guard var revision = doc.directory, !revision.digest.isEmpty else { throw Refusal(.stale) }
        let view = try directory.project(inputs(roster), roster: roster, revision: &revision)
        try Self.requireMatch(op, view)
        guard revision == doc.directory else { throw Refusal(.stale) }
        try access.check()
    }

    static func requireMatch(_ op: AssistantOperation, _ view: ComputerDirectory) throws {
        guard op.routes(to: view.computer), op.computer == view.computer, op.revision == view.revision,
              let row = view.entries.first(where: { $0.identity == op.target }) else { throw Refusal(.stale) }
        let name: String?
        let character: AssistantCharacter?
        switch op.action {
        case .create(let n, let c, _):
            if let reason = view.reason { throw Refusal(Code(rawValue: reason.rawValue) ?? .unavailable) }
            if HostContext.hostVariablePresent && !HostContext.managesExtras { throw Refusal(.updateHost) }
            name = n
            character = c
        case .edit(let n, let c):
            guard n.map({ !$0.utf8.elementsEqual(row.name.utf8) }) == true || (c != nil && c != row.character)
            else { throw Refusal(.stale) }
            name = n
            character = c
        case .delete(let confirmed):
            guard !op.target.isMain, confirmed.utf8.elementsEqual(row.name.utf8) else { throw Refusal(.stale) }
            name = nil
            character = nil
        default: throw Refusal(.invalid)
        }
        for entry in view.entries where op.action.kind == .create || entry.identity != op.target {
            if entry.name.lowercased() == name?.lowercased() { throw Refusal(.nameTaken) }
            if entry.character == character { throw Refusal(.characterTaken) }
        }
        guard op.matches(view) else { throw Refusal(.stale) }
    }

    /// One change at a time. No waiting on the conversation actor or holding
    /// registry.lock across a child. A momentary obstacle is tried again,
    /// and an operation that the journal still holds open is settled before
    /// its outcome is told. Resubmit the same operation after a lost reply.
    func apply(_ op: AssistantOperation, access: Access,
               hostDraft: PickerService.CreationDraft? = nil) async throws -> Result {
        let deadline = DispatchTime.now() + AssistantChanges.answerSeconds
        trail.begin()
        func told(_ result: Result) -> Result {
            if !result.code.ok {
                print("[assistants] \(op.action.kind.rawValue) not done: \(result.code.rawValue), step \(trail.step)\(trail.why)")
            }
            return result
        }
        while true {
            let result: Result
            do {
                result = try await AssistantChanges.turn(until: deadline) {
                    try await attempt(op, access: access, hostDraft: hostDraft)
                }
            } catch is Interrupted {
                return told(try Result(for: op, code: .unavailable))
            } catch { result = try Result(for: op, code: Self.code(error)) }
            let standing = Journal.standing(op, caller: access.caller, computer: access.computer)
            let final = Self.certain(result.code, standing) && !(result.code == .busy && standing == .absent)
            guard !final, !Task.isCancelled, DispatchTime.now() < deadline else { return told(result) }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// The same for whoever tells somebody the outcome. A refusal of a
    /// change that has already begun is not its end: that is thrown, and
    /// never told as "nothing was changed".
    func settled(_ op: AssistantOperation, access: Access,
                 hostDraft: PickerService.CreationDraft? = nil) async throws -> Result {
        let result = try await apply(op, access: access, hostDraft: hostDraft)
        let standing = Journal.standing(op, caller: access.caller, computer: access.computer)
        guard Self.certain(result.code, standing) else { throw Refusal(.unavailable) }
        return result
    }

    /// What the journal holds for one operation.
    enum Standing: Equatable { case absent, open, closed(Code), unknown }

    /// Whether a refusal may be told as the end of this operation. It is
    /// not while the journal holds the operation open, or closed with
    /// another outcome that could not be read back just now.
    static func certain(_ code: Code, _ standing: Standing) -> Bool {
        if [.applied, .conflict, .invalid].contains(code) { return true }
        switch standing {
        case .absent: return true
        case .closed(let saved): return saved == code || ![.busy, .unavailable, .revoked].contains(code)
        case .open, .unknown: return false
        }
    }

    private func attempt(_ op: AssistantOperation, access: Access,
                         hostDraft: PickerService.CreationDraft?) async throws -> Result {
        func failure(_ code: Code) throws -> Result { try Result(for: op, code: code) }
        func authorize(_ access: Access) throws { try AssistantChanges.wait { try self.authorize(access) } }
        func current(_ access: Access) throws -> ComputerDirectory { try AssistantChanges.wait { try self.current(access) } }
        do {
            trail.at("permission")
            try authorize(access)
            guard op.routes(to: access.computer), op.computer == access.computer,
                  op.revision != nil, [.create, .edit, .delete].contains(op.action.kind)
            else { return try failure(.invalid) }
            trail.at("journal")
            let journal = try Journal()
            defer { journal.close() }
            try authorize(access)
            let slot = try journal.slot(op, access)
            let body = RuntimeFS.sha256(Data(op.json.encoded().utf8))
            let previous = try journal.read(slot)
            if let previous, previous.body != body {
                try authorize(access)
                return try failure(.conflict)
            }
            // It can't be stopped, and may hold a lock of the steps below.
            if previous == nil, op.action.kind == .delete, Self.suspended(op.target) {
                trail.at("suspended assistant")
                return try failure(.stopFailed)
            }
            trail.at("earlier change")
            try AssistantChanges.wait { try recover(journal, access) }
            trail.at("list")
            let view = try current(access)
            guard let main = view.entries.first?.identity else { throw Refusal(.unavailable) }
            if let record = try journal.read(slot) {
                trail.at("stored result")
                guard record.body == body, record.main == main.generation, record.computer == view.computer.hex
                else { throw Refusal(.stale) }
                return try AssistantChanges.wait { try replay(record, op, access, journal, view) }
            }

            trail.at("record")
            let (record, observed) = try journal.begin(op, view, slot: slot, body: body,
                                                       sampleOwner: liveRename != nil,
                                                       authorize: { try authorize(access) })
            var mirrored = false
            do {
                trail.at("request")
                try Self.requireMatch(op, view)
                try authorize(access)
                switch op.action {
                case .create(let name, let character, let choice):
                    var selection: Selection?
                    // A bound local draft also requires a plan for inheritance.
                    // Check only new work. The original v1 body still owns
                    // replay, even after the primary has changed its AI.
                    if choice != nil || hostDraft != nil {
                        trail.at("AI choice")
                        guard let choose else { throw Refusal(.unavailable) }
                        let plan = try await choose(op, access)
                        try authorize(access)
                        if let hostDraft {
                            guard case .local = access.caller, hostDraft.matches(plan.snapshot),
                                  plan.mainDigest != nil, plan.childDigest != nil else { throw Refusal(.stale) }
                        }
                        if choice != nil, !op.matches(plan.snapshot, listing: plan.listing) { throw Refusal(.stale) }
                        selection = plan
                    }
                    let creation = Creation(service: self, op: op, access: access, journal: journal,
                                            receipt: record, selection: selection)
                    try await AssistantControl.create(.init(profile: record.profile, displayName: name,
                                                           homeFolder: home(record.profile), character: character,
                                                           lifecycle: creation), autostart: true)
                case .edit(let name, let character):
                    try await edit(op, access, record, journal, view, name, character, observed: observed)
                    if op.target.isMain, let spelling = record.spelling { try mainMirrored?(spelling) }
                    mirrored = true
                case .delete:
                    try await delete(op, access, record, journal)
                default: throw Refusal(.invalid)
                }
                try checkpoint(.afterPublication)
            } catch let stop as Interrupted {
                throw stop
            } catch {
                // A failed fsync or lost owner reply may follow the rename.
                // Only a matching witness can turn this into success.
                trail.failed(error)
                trail.end()
                let code = Self.code(error)
                try AssistantChanges.wait { try repairFailure(record, journal, code) }
            }
            try authorize(access)
            try AssistantChanges.wait { try recover(journal, access, mirrored: mirrored) }
            let fresh = try current(access)
            guard let saved = try journal.read(slot), saved.transaction == record.transaction,
                  saved.code != nil else { throw Refusal(.unavailable) }
            return try AssistantChanges.wait { try replay(saved, op, access, journal, fresh) }
        } catch let stop as Interrupted { throw stop }
        catch {
            trail.failed(error)
            return try failure(Self.code(error))
        }
    }

    static func code(_ error: Error) -> Code {
        if let refusal = error as? Refusal { return refusal.code.ok ? .unavailable : refusal.code }
        if error is PhoneRequestValidity.Revoked || error is CancellationError { return .revoked }
        if error is EnrollmentWait || error is ChatGPTShare.Busy || AssistantChanges.passing(error) { return .busy }
        if let failure = error as? Directory.Failure {
            switch failure {
            case .busy: return .busy
            case .stale: return .stale
            case .full: return .full
            case .characterTaken: return .characterTaken
            default: break
            }
        }
        return .unavailable
    }
}
