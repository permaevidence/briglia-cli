import BrigliaLink
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// One selected Link owner. All paths and the device (including any
/// association) come from the owner, never from a picker operation.
struct PhonePickerAuthority: Sendable {
    typealias File = PhonePrivateFile
    typealias Denied = PhonePrivateFile.Unknown

    struct Evidence: Equatable, Sendable {
        let scope: PickerService.Scope
        let authority: UpgradeAuthority
        let binding: String
        // A live request must recapture after a physical store or directory
        // mirror change. These stamps deliberately do not survive restart.
        let stamps: [String]
    }

    let main: PhoneMainMembership
    let extra: PhoneExtraMembership?
    let configuration: URL
    let assistant: LinkPublicKey
    let device: LinkDevice
    let wipe: Int64
    let generation: String?
    let owner: @Sendable () throws -> Void
    let localStore: @Sendable (LinkPublicKey) throws -> String
    var root: URL { extra?.root ?? main.root }
    var profile: String { extra?.profile ?? AssistantProfile.defaultName }
    private var identity: PhonePublicIdentity { extra?.identity ?? main.identity }

    /// The caller can already own publication and the exclusive local
    /// settings lock. Only the initial capture probes the local settings
    /// lock. Subsequent calls use physical stamps and nonblocking readers.
    func withEvidence<T>(capturing: Bool = false, _ body: (Evidence) throws -> T) throws -> T {
        try withEvidence(capturing: capturing, delegatedHandoff: false, body)
    }

    // The relay's delegated permission already holds registry, membership
    // and its own store. Recheck the public binding without retaking them.
    func permitsDelivery(_ expected: Evidence, send: () -> Bool) -> Bool {
        (try? withEvidence(capturing: false, delegatedHandoff: device.association != nil) { value in
            value == expected && send()
        }) == true
    }

    private func withEvidence<T>(capturing: Bool, delegatedHandoff: Bool,
                                 _ body: (Evidence) throws -> T) throws -> T {
        guard !Task.isCancelled else { throw Denied() }
        guard UpgradeAuthority.publication.try() else { throw Denied(busy: true) }
        defer { UpgradeAuthority.publication.unlock() }
        try owner()
        try File.directory(root)
        try File.directory(configuration)
        try File.directory(main.root)
        var readers: [ProfileFileLock] = []
        defer { withExtendedLifetime(readers) {} }
        if extra != nil {
            // Provisioned on main before numbered operations are enabled.
            // A replacement on the other process must exclude our handoff.
            readers.append(try File.lock(main.root.appendingPathComponent(MemoryReplacementLock.url.lastPathComponent)))
        }
        let paths = AssistantRegistry.Paths(root: main.registry,
            machineRoot: main.root.appendingPathComponent("machine", isDirectory: true))
        // A delegated view already holds the registry reader. Keep that
        // same view through the decision instead of taking it twice.
        let inherited: PhoneExtraMembership.View?
        if !delegatedHandoff, device.association != nil, let extra {
            let view = try extra.view(key: assistant, lockOwnStore: false)
            readers += view.locks
            if let store = main.storeLock {
                try File.directory(store.deletingLastPathComponent())
                readers.append(try File.lock(store))
            }
            inherited = view
        } else { inherited = nil }
        let doc = try directory(paths, holding: &readers, registryHeld: delegatedHandoff || inherited != nil)
        guard let first = doc.record(AssistantProfile.defaultName), let row = doc.record(profile),
              extra == nil || generation == row.generation else { throw Denied() }
        let target = try AssistantIdentity(id: profile, generation: row.generation, key: assistant)
        var stamps = [try localStore(assistant)]
        if let extra, let config = extra.config {
            try File.profileParent(config)
            try File.profileParent(root)
            let mirror = DirectoryIdentity(profile: profile, generation: row.generation,
                                           main: first.generation, name: row.displayName)
            guard config.path == mirror.config.path, root.path == mirror.data.path,
                  let metadata = try File.info(AssistantProfile.metadataURL(profile)),
                  let document = try File.info(mirror.document) else { throw Denied() }
            stamps += [PhonePublicIdentity.fileStamp(metadata), PhonePublicIdentity.fileStamp(document)]
            // Factory only, before entering the settings writer. Under the
            // writer, compare all inputs to the already verified projection.
            if capturing {
                guard try mirror.resolve(holding: &readers) == assistant else { throw Denied() }
            }
        }
        guard try identity.stamp() == stamps[0], device.key != assistant,
              device.pairingGeneration > 0, wipe >= 0 else { throw Denied() }
        let reset = try File.epoch(root)
        let grant = try Self.grant(configuration)
        let authority = UpgradeAuthority.phone(device, link: assistant.hex, epoch: reset, wipe: wipe, switchEpoch: grant)
        var fields = ["phone-picker-v1", first.generation, row.generation, profile, assistant.hex,
                      try Self.replacement(root), reset, grant ?? "", String(wipe)]
        // This is kept with a waiting choice. The numbers of disk and file
        // can be others after a restart, so they never go in.
        for folder in [root, configuration, main.root] { _ = try Self.directoryID(folder) }
        let computer: LinkPublicKey
        let local = root.appendingPathComponent(LinkFile.pairings.rawValue)
        guard let data = try File.read(local) else { throw Denied() }
        let bytes = Array(data)
        if let association = device.association {
            let record: PhoneMainMembership.Record
            let binding: Data
            let delegation: DelegationAuthority
            if delegatedHandoff {
                guard let extra, let pin = try File.read(extra.pin, limit: 32),
                      var saved = try main.record(), saved.computer == association.computer.hex,
                      try main.belongs(saved), saved.epoch == (try File.epoch(main.root))
                else { throw Denied() }
                let committed = try main.committed(association.computer)
                try saved.reconcile(committed, adding: false)
                record = saved
                binding = pin
                delegation = DelegationAuthority(main: committed, target: target)
            } else {
                guard let view = inherited else { throw Denied() }
                record = view.record
                binding = view.binding
                delegation = view.authority
            }
            computer = delegation.main.computer
            guard target == delegation.target,
                  AssistantLink.matchesDelegatedPairing(bytes, authority: delegation, assistant: assistant,
                      association: association, device: device.key, pairing: device.pairingGeneration, wipe: wipe),
                  record.exits["\(association.mainPhone.hex).\(association.mainPairing)"] == nil,
                  let upstream = try File.read(main.pairings) else { throw Denied() }
            // The predicate validates the whole document and unique record,
            // but does not expose pairedAt. Compare that last public input
            // from the very same bytes before accepting the pairing ID.
            let parsed = try LinkJSON.parse(bytes: bytes, maximumBytes: File.limit)
            guard let entry = parsed.member("devices")?.arrayValue?.first(where: {
                $0.member("key") == .string(device.key.hex)
            }), entry.member("paired") == .integer(device.pairedAt),
                extra?.config == nil || entry.member("wipeAcked") == .integer(wipe) else { throw Denied() }
            let original = try AssistantLink.storedPairings(Array(upstream))
            guard original.wipe == delegation.main.wipe, let phone = original.devices.first(where: {
                $0.key == association.mainPhone && $0.pairingGeneration == association.mainPairing
            }) else { throw Denied() }
            let pairing = ConversationManager.pairingID(assistant: computer.hex, phone: phone.key,
                generation: phone.pairingGeneration, pairedAt: phone.pairedAt, resetEpoch: record.epoch)
            fields += ["inherited", LinkHex.encode(Array(binding)), phone.key.hex,
                       String(phone.pairingGeneration), pairing, String(original.wipe)]
            try appendComputer(record, to: &fields)
        } else {
            let stored = try AssistantLink.storedPairings(bytes)
            guard stored.wipe == wipe, let current = stored.devices.first(where: { $0.key == device.key }),
                  extra?.config == nil || current.wipeAcknowledged == wipe,
                  authority == UpgradeAuthority.phone(current, link: assistant.hex, epoch: reset,
                                                      wipe: stored.wipe, switchEpoch: grant) else { throw Denied() }
            if extra != nil {
                // A standalone extra has no inheritance pin. The projection
                // identifies its computer only. It grants no main rights.
                let saved = try projection(holding: &readers)
                computer = try LinkPublicKey(hex: saved.computer)
                fields.append("standalone")
                try appendComputer(saved, to: &fields)
            } else {
                computer = assistant
                let membership = try MainMembership(computer: computer, pairings: bytes)
                guard membership.active[device.key] == device.pairingGeneration else { throw Denied() }
                fields.append("main")
                if try File.info(main.lockURL) != nil || File.info(main.document) != nil {
                    let saved = try projection(holding: &readers)
                    // Only checked, not part of the binding: the list comes
                    // with the first other assistant, and a choice that
                    // waits meanwhile stays the same choice.
                    guard saved.computer == computer.hex, saved.active[device.key.hex] == device.pairingGeneration,
                          saved.exits["\(device.key.hex).\(device.pairingGeneration)"] == nil else { throw Denied() }
                }
            }
        }
        guard try readers.allSatisfy({ try MainIdentity.named($0) }),
              device.key != computer, target.isMain == (computer == assistant),
              try identity.stamp() == stamps[0], try Self.grant(configuration) == grant else { throw Denied() }
        try owner()
        let binding = RuntimeFS.sha256(Data(LinkJSON.array(fields.map(LinkJSON.string)).encoded().utf8))
        return try body(Evidence(scope: .init(computer: computer, target: target), authority: authority,
                                 binding: binding, stamps: stamps))
    }

    private func directory(_ paths: AssistantRegistry.Paths, holding readers: inout [ProfileFileLock],
                           registryHeld: Bool) throws
        -> AssistantRegistry.Document {
        var doc: AssistantRegistry.Document
        switch AssistantRegistry.presence(paths) {
        case .present:
            try File.directory(paths.root)
            if !registryHeld { readers.append(try File.lock(paths.lock)) }
            guard try File.info(paths.registry) != nil, let saved = try AssistantRegistry.read(paths) else { throw Denied() }
            doc = saved
        case .absent:
            guard extra == nil else { throw Denied() }
            try File.inner(paths.machine)
            readers.append(try File.lock(paths.identityLock))
            guard try File.info(paths.firstAssistant) != nil,
                  AssistantRegistry.presence(paths) == .absent else { throw Denied() }
            doc = try MachineDirectory.solo(paths, name: AssistantName.defaultName, initialize: false)
        case .unreadable: throw Denied()
        }
        try MachineDirectory.assign(&doc)
        _ = try MachineDirectory.roster(doc)
        return doc
    }

    private func projection(holding readers: inout [ProfileFileLock]) throws -> PhoneMainMembership.Record {
        readers.append(try File.lock(main.lockURL))
        if extra != nil, let lock = main.storeLock { readers.append(try File.lock(lock)) }
        guard var record = try main.record(), try main.belongs(record),
              record.epoch == (try File.epoch(main.root)),
              UUID(uuidString: record.identity)?.uuidString == record.identity else { throw Denied() }
        let live = try main.committed(LinkPublicKey(hex: record.computer))
        try record.reconcile(live, adding: false)
        return record
    }

    private func appendComputer(_ record: PhoneMainMembership.Record, to fields: inout [String]) throws {
        guard UUID(uuidString: record.identity)?.uuidString == record.identity else { throw Denied() }
        fields += [record.computer, record.identity, record.epoch, try Self.replacement(main.root)]
        if let store = main.storeLock {
            _ = try Self.directoryID(store.deletingLastPathComponent())
            fields.append(try Self.grant(store.deletingLastPathComponent()) ?? "")
        }
    }

    private static func grant(_ config: URL) throws -> String? {
        let url = config.appendingPathComponent(PhoneGrantEpoch.url.lastPathComponent)
        guard let bytes = try File.read(url, limit: 32) else { return nil }
        guard let value = String(data: bytes, encoding: .utf8), UpgradeGeneration.hex(value) else { throw Denied() }
        return value
    }

    static func directoryID(_ url: URL) throws -> String {
        var value = stat()
        guard stat(url.path, &value) == 0, value.st_uid == geteuid(),
              value.st_mode & S_IFMT == S_IFDIR, value.st_mode & 0o077 == 0 else { throw Denied() }
        return "\(value.st_dev)/\(value.st_ino)"
    }

    private static func replacement(_ root: URL) throws -> String {
        let url = root.appendingPathComponent(ReplacementEpoch.fileName)
        guard let bytes = try File.read(url, limit: 32) else { return "0" }
        guard let value = Int(String(decoding: bytes.dropLast(), as: UTF8.self)), value > 0,
              bytes.elementsEqual("\(value)\n".utf8) else { throw Denied() }
        return String(value)
    }
}
