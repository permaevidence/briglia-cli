import BrigliaLink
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

/// Local configuration belongs to the installation, including when there is
/// no phone. Only the default process can project it as a Link directory.
struct MachineDirectory {
    typealias Registry = AssistantRegistry
    typealias Document = Registry.Document
    typealias Record = Registry.Record

    enum Failure: Error, Equatable, LocalizedError, CustomStringConvertible {
        case damaged, unavailable, busy, stale, characterTaken, full, missingKey, invalidKey, phoneReset

        var errorDescription: String? { description }
        var description: String {
            switch self {
            case .damaged, .unavailable: return "Briglia can't read its list of assistants. Restart Briglia, then try again."
            case .busy: return "Another change to the assistants is in progress. Try again in a moment."
            case .stale: return "The assistants changed. Refresh the list and try again."
            case .characterTaken: return "Another assistant already uses that character."
            case .full: return "Every character is already in use."
            case .missingKey: return "The phone link isn't set up yet. Open Phone app in briglia menu."
            case .invalidKey: return "Briglia can't read the phone link. Restart Briglia, then try again."
            case .phoneReset: return "Reset the phone link again (briglia menu, Phone app), then try again."
            }
        }
    }

    /// The digest detects changes originating outside the registry (including
    /// link keys, the computer name and capabilities). Never a roster cache.
    struct Revision: Codable, Equatable {
        var number: Int64 = 1
        var digest: String = ""

        func validate() throws {
            guard (1...9_007_199_254_740_991).contains(number),
                  digest.isEmpty || (digest.utf8.count == 64 && LinkHex.decode(digest) != nil)
            else { throw Failure.damaged }
        }

        mutating func advance() throws {
            try validate()
            number += 1
            digest = ""
            try validate()
        }
    }

    struct Member: Equatable, Sendable {
        let id: String
        let generation: String
        let name: String
        let character: AssistantCharacter
    }

    struct Roster: Equatable, Sendable {
        let revision: Int64
        let members: [Member]
    }

    var paths: Registry.Paths = .live
    var readName: () throws -> String = AssistantName.strictCurrent
    var readMain: () -> PhoneLinkStored<LinkPublicKey> = PhoneLinkKeyStore.mainPublicIdentity

    /// A settled solo file has no copy of the user's name or of any Link key.
    /// Once the registry takes over, never resurrect an old solo roster
    /// if registry.json later disappears.
    private struct First: Codable {
        let version: Int
        let generation: String
        let character: String
        let revision: Revision
        var lifecycle: AssistantLifecycle.Witness? = nil
        // A committed solo edit waiting for its local mirror. No subsequent
        // edit or first activation may seed a roster with the old spelling.
        var pendingName: String? = nil
    }

    static func validGeneration(_ generation: String) -> Bool {
        generation.utf8.count == 36 && UUID(uuidString: generation)?.uuidString.lowercased() == generation
    }

    /// Called only following an absent registry check. First add also uses
    /// this path while holding both identity-tx.lock and registry.lock.
    static func solo(_ paths: Registry.Paths, name: String, initialize: Bool) throws -> Document {
        let first: First
        if let data = try Registry.readFile(paths.firstAssistant, limit: 4096) {
            guard let json = try? LinkJSON.parse(bytes: Array(data), maximumBytes: 4096),
                  json.members?.count == (json.member("lifecycle") == nil ? 4 : 5) + (json.member("pendingName") == nil ? 0 : 1),
                  json.member("pendingName") != .null,
                  json.member("lifecycle") != .null, json.member("revision")?.members?.count == 2,
                  let saved = try? JSONDecoder().decode(First.self, from: data),
                  saved.version == 1, validGeneration(saved.generation),
                  AssistantCharacter(rawValue: saved.character) != nil else { throw Failure.damaged }
            try saved.revision.validate()
            guard saved.pendingName == nil else { throw Failure.busy }
            first = saved
        } else {
            guard initialize else { throw Failure.unavailable }
            first = First(version: 1, generation: UUID().uuidString.lowercased(),
                          character: AssistantCharacter.bree.rawValue, revision: Revision())
        }
        var record = Registry.newRecord(name: AssistantProfile.defaultName, displayName: name, generation: first.generation)
        record.character = first.character
        return Document(version: 1, records: [record], directory: first.revision, lifecycle: first.lifecycle)
    }

    static func encodedSolo(_ doc: Document, pendingName: String? = nil) throws -> Data {
        guard doc.records.count == 1, let record = doc.record(AssistantProfile.defaultName),
              let character = record.character, let revision = doc.directory else { throw Failure.damaged }
        return try JSONEncoder().encode(First(version: 1, generation: record.generation,
                                              character: character, revision: revision, lifecycle: doc.lifecycle, pendingName: pendingName))
    }

    /// Under identity-tx.lock, complete only the already committed spelling.
    static func finishSoloName(_ paths: Registry.Paths, witness: AssistantLifecycle.Witness,
                               generation: String, revision: Int64, spelling: String) throws {
        guard !Registry.exists(paths), let data = try Registry.readFile(paths.firstAssistant, limit: 4096),
              var first = try? JSONDecoder().decode(First.self, from: data),
              first.version == 1, first.generation == generation, first.revision.number == revision,
              first.lifecycle == witness, witness.phase == .applied else { throw Failure.stale }
        guard let name = first.pendingName else { return }
        guard AssistantName.isExact(name), RuntimeFS.sha256(Data(name.utf8)) == spelling else { throw Failure.damaged }
        try KeychainHelper.save(key: KeychainHelper.assistantNameKey, value: name)
        first.pendingName = nil
        try PrivateStorage.writeAtomically(try JSONEncoder().encode(first), to: paths.firstAssistant, mode: 0o600)
    }

    static func pendingSolo(_ paths: Registry.Paths) throws -> AssistantLifecycle.Witness? {
        guard !Registry.exists(paths), let data = try Registry.readFile(paths.firstAssistant, limit: 4096),
              let json = try? LinkJSON.parse(bytes: Array(data), maximumBytes: 4096),
              json.member("pendingName") != nil else { return nil }
        return try JSONDecoder().decode(First.self, from: data).lifecycle
    }

    private static let retired = Data(#"{"registered":true}"#.utf8)

    /// A one-way marker, never read as an identity. Only after a successful
    /// first activation or when opening a complete, already-active registry.
    static func retireSolo(_ paths: Registry.Paths) throws {
        let data = retired
        if let prior = try Registry.readFile(paths.firstAssistant, limit: 4096) {
            if prior == data { return }
            // Only retire a valid solo file. A damaged or unfinished
            // identity must not be overwritten as a side effect of a read.
            _ = try solo(paths, name: AssistantName.defaultName, initialize: false)
        }
        try PrivateStorage.ensureDirectory(paths.machine)
        try PrivateStorage.writeAtomically(data, to: paths.firstAssistant, mode: 0o600)
    }

    /// Called before inserting or deleting any row, so an old installation
    /// keeps its assignments across deletion, rename and ID reuse. The order
    /// is main first followed by registry insertion order, never display text.
    static func assign(_ doc: inout Document) throws {
        let rows = doc.records
        guard (1...AssistantProfile.maxProfiles).contains(rows.count),
              let main = doc.index(AssistantProfile.defaultName),
              Set(rows.map(\.name)).count == rows.count,
              Set(rows.map(\.generation)).count == rows.count,
              rows.allSatisfy({ ($0.name == AssistantProfile.defaultName || AssistantProfile.isUsableExtraName($0.name)) &&
                  validGeneration($0.generation) }) else { throw Failure.damaged }
        if let revision = doc.directory {
            try revision.validate()
            let characters = rows.compactMap { $0.character.flatMap(AssistantCharacter.init(rawValue:)) }
            guard Set(characters).count == rows.count else { throw Failure.damaged }
            return
        }
        guard rows.allSatisfy({ $0.character == nil }) else { throw Failure.damaged }
        let order = [main] + rows.indices.filter { $0 != main }
        for (index, character) in zip(order, AssistantCharacter.allCases) {
            doc.records[index].character = character.rawValue
        }
        doc.directory = Revision()
    }

    static func available(_ requested: AssistantCharacter?, in doc: Document,
                          excluding id: String? = nil) throws -> AssistantCharacter {
        let used = Set(doc.records.filter { $0.name != id }.compactMap(\.character))
        if let requested {
            guard !used.contains(requested.rawValue) else { throw Failure.characterTaken }
            return requested
        }
        guard let free = AssistantCharacter.allCases.first(where: { !used.contains($0.rawValue) })
        else { throw Failure.full }
        return free
    }

    static func roster(_ doc: Document) throws -> Roster {
        guard let revision = doc.directory, let main = doc.index(AssistantProfile.defaultName),
              Set(doc.records.map { $0.displayName.lowercased() }).count == doc.records.count
        else { throw Failure.damaged }
        let order = [main] + doc.records.indices.filter { $0 != main }
        let members = try order.map { i -> Member in
            let row = doc.records[i]
            guard row.state == "active", row.addingOp == nil, row.removingOp == nil else { throw Failure.busy }
            guard AssistantName.isExact(row.displayName),
                  let character = row.character.flatMap(AssistantCharacter.init(rawValue:)) else { throw Failure.damaged }
            return Member(id: row.name, generation: row.generation, name: row.displayName, character: character)
        }
        return Roster(revision: revision.number, members: members)
    }

    /// Read-only, including on an uninitialized or damaged installation.
    /// No lock files or keys are created. A diagnostic is never a write basis.
    func status() throws -> Roster {
        guard AssistantProfile.isDefault else { throw Failure.unavailable }
        if var doc = try Registry.read(paths) {
            try Self.assign(&doc)
            return try Self.roster(doc)
        }
        // A solo name and character live in different files. Use the
        // existing lock read-only so status cannot see half of an edit.
        let fd = open(paths.identityLock.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { throw Failure.busy }
        let doc = try Self.solo(paths, name: readName(), initialize: false)
        guard Registry.presence(paths) == .absent else { throw Failure.busy }
        return try Self.roster(doc)
    }

    static func identityLock(_ paths: Registry.Paths, at lockURL: URL? = nil, wait: Double = 2) throws -> ProfileFileLock {
        if lockURL == nil { try paths.ensureMachineDirectory() }
        switch ProfileFileLock.take(lockURL ?? paths.identityLock, waitSeconds: wait) {
        case .acquired(let lock): return lock
        case .busy: throw AssistantName.Refusal(IdentityChange.identityBusyMessage, busy: true)
        case .failed(let why): throw AssistantName.Refusal(why)
        }
    }

    /// Explicit provisioning (also at main startup). No dependency on Link,
    /// phone preferences, the room, or a working status service.
    @discardableResult
    func prepare(wait: Double = 2) throws -> Roster {
        try update(initialize: true, wait: wait) { roster, _ in roster }
    }

    nonisolated(unsafe) private static var starting: Bool?

    /// Once in each process, at the start of the first assistant and before
    /// anybody is told the list.
    static func begin() { if starting == nil { starting = true } }

    /// Settings from a backup count on from an older number, and a phone
    /// ignores a lower one than it last saw. So the first list after a start
    /// goes on from the present time. Never lower: the clock may be wrong.
    private static func resume(_ doc: inout Document) {
        let next = max(doc.directory?.number ?? 1, Int64(Date().timeIntervalSince1970))
        doc.directory?.number = next
    }

    /// Without a phone key nobody has seen a list yet.
    private var resumes: Bool {
        guard Self.starting == true, case .value = readMain() else { return false }
        return true
    }

    private func update<T>(initialize: Bool, wait: Double = 2, registryWait: Double = Registry.lockWaitSeconds,
                           _ body: (Roster, inout Revision) throws -> T) throws -> T {
        guard AssistantProfile.isDefault else { throw Failure.unavailable }
        let identity = try Self.identityLock(paths, wait: wait)
        defer { identity.release() }
        let starting = resumes
        let result: T
        if Registry.exists(paths) {
            result = try Registry.withLock(paths, waitSeconds: registryWait) { stored -> T in
                guard var doc = stored else { throw Failure.unavailable }
                // Version 0.2.86 drops the revision when it writes this
                // file. An assistant that still runs it can do so any time.
                let returned = try doc.directory == nil && Registry.readFile(paths.firstAssistant, limit: 4096) == Self.retired
                try Self.assign(&doc)
                if returned || starting { Self.resume(&doc) }
                // Refused while a change is open: that one counts on the
                // number of the list it was asked for.
                let roster = try Self.roster(doc)
                guard var revision = doc.directory else { throw Failure.damaged }
                let result = try body(roster, &revision)
                try Self.retireSolo(paths)
                doc.directory = revision
                stored = doc
                return result
            }
        } else {
            var doc = try Self.solo(paths, name: readName(), initialize: initialize)
            let stored = doc.directory
            if starting { Self.resume(&doc) }
            let roster = try Self.roster(doc)
            guard var revision = doc.directory else { throw Failure.damaged }
            result = try body(roster, &revision)
            if revision != stored || !FileManager.default.fileExists(atPath: paths.firstAssistant.path) {
                doc.directory = revision
                try PrivateStorage.writeAtomically(try Self.encodedSolo(doc), to: paths.firstAssistant, mode: 0o600)
            }
        }
        if starting { Self.starting = false }
        return result
    }

    enum Creation: Sendable { case available, updateHost, busy, unavailable }

    struct Observation: Sendable {
        let identity: AssistantIdentity
        let state: ComputerDirectory.State
    }

    struct Inputs: Sendable {
        let computer: LinkPublicKey
        let name: String
        let creation: Creation
        var observations: [Observation] = []
    }

    /// Supply fresh public observations for this computer. Missing activity
    /// is unknown, never evidence of deletion or of a disconnected phone.
    /// A failed probe must not substitute a previously cached key.
    func build(_ inputs: Inputs) throws -> ComputerDirectory {
        guard inputs.observations.count <= AssistantProfile.maxProfiles, inputs.name.utf8.count <= 256
        else { throw Failure.damaged }
        return try update(initialize: false) { roster, revision in
            try project(inputs, roster: roster, revision: &revision)
        }
    }

    /// Resolve on the exact roster whose revision will be published. Never
    /// fill a newly arrived row with an implicit missing key.
    func build(initialize: Bool = false, resolving inputs: (Roster) throws -> Inputs) throws -> ComputerDirectory {
        try update(initialize: initialize, wait: 0, registryWait: 0) { roster, revision in
            try project(inputs(roster), roster: roster, revision: &revision)
        }
    }

    /// Also used inside an existing publication transaction. Never take
    /// identity or registry locks recursively to revalidate an operation.
    func project(_ inputs: Inputs, roster: Roster, revision: inout Revision) throws -> ComputerDirectory {
        guard inputs.observations.count <= AssistantProfile.maxProfiles, inputs.name.utf8.count <= 256
        else { throw Failure.damaged }
        switch readMain() {
        case .absent: throw Failure.missingKey
        case .unreadable: throw Failure.busy
        case .value(let key): guard key == inputs.computer else { throw Failure.stale }
        }
        var observed: [String: Observation] = [:]
        for sample in inputs.observations {
            let identity = sample.identity
            guard observed[identity.id] == nil,
                  roster.members.contains(where: { $0.id == identity.id && $0.generation == identity.generation }),
                  !identity.isMain || identity.key == inputs.computer else { throw Failure.stale }
            observed[identity.id] = sample
        }
        let reason: ComputerDirectory.Block?
        if roster.members.count == AssistantProfile.maxProfiles { reason = .full }
        else {
            switch inputs.creation {
            case .available: reason = nil
            case .updateHost: reason = .updateHost
            case .busy: reason = .busy
            case .unavailable: reason = .unavailable
            }
        }
        func project(_ number: Int64, activity: Bool) throws -> ComputerDirectory {
            let entries = try roster.members.map { row -> ComputerDirectory.Entry in
                let sample = observed[row.id]
                let key = row.id == AssistantProfile.defaultName ? inputs.computer : sample?.identity.key
                let identity = try AssistantIdentity(id: row.id, generation: row.generation, key: key)
                return try .init(identity: identity, character: row.character, name: row.name,
                                 state: activity ? (sample?.state ?? .unknown) : .unknown)
            }
            return try ComputerDirectory(computer: inputs.computer, revision: number,
                                         name: activity ? inputs.name : ComputerName.fallback,
                                         reason: reason, entries: entries)
        }
        let stable = try project(1, activity: false).json.encoded()
        let fingerprint = LinkHex.encode(SHA256.hash(data: Data(stable.utf8)))
        if !revision.digest.isEmpty && revision.digest != fingerprint { try revision.advance() }
        revision.digest = fingerprint
        let directory = try project(revision.number, activity: true)
        guard LinkJSON.string(directory.json.encoded()).encoded().utf8.count <= 24_000 else { throw Failure.damaged }
        return directory
    }
}
