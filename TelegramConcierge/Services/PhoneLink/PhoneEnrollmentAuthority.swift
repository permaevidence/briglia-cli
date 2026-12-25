import BrigliaLink
import Foundation

/// This record contains only public values. Both ends compare it with
/// independent live evidence. The reset epoch is part of the journal pin.
struct PhoneEnrollmentIntent: Sendable {
    typealias File = PhonePrivateFile
    typealias Denied = PhonePrivateFile.Unknown

    let operation: AssistantOperation
    let phone: LinkPublicKey
    let pairing: Int64
    let wipe: Int64
    let journal: String

    var json: LinkJSON {
        .object([.init("operation", operation.json), .init("phone", .string(phone.hex)),
                 .init("pairing", .integer(pairing)), .init("wipe", .integer(wipe)), .init("journal", .string(journal))])
    }

    init(operation: AssistantOperation, phone: LinkPublicKey, pairing: Int64, wipe: Int64, journal: String) throws {
        guard case .enroll(let device) = operation.action, device != phone, phone != operation.computer,
              pairing > 0, wipe >= 0, UUID(uuidString: journal)?.uuidString == journal else { throw Denied() }
        self.operation = operation
        self.phone = phone
        self.pairing = pairing
        self.wipe = wipe
        self.journal = journal
    }

    init(json: LinkJSON) throws {
        guard let op = json.member("operation"), let phone = json.member("phone")?.stringValue,
              let pairing = json.member("pairing")?.integerValue, let wipe = json.member("wipe")?.integerValue,
              let journal = json.member("journal")?.stringValue else { throw Denied() }
        try self.init(operation: AssistantOperation(json: op), phone: LinkPublicKey(hex: phone),
                      pairing: pairing, wipe: wipe, journal: journal)
        guard self.json == json else { throw Denied() }
    }

    func resolve(_ key: LinkPublicKey) throws -> LinkAssociation {
        let row = operation.target
        guard case .enroll(let device) = operation.action, row.key == nil || row.key == key else { throw Denied() }
        return try LinkAssociation(computer: operation.computer, mainPhone: phone, mainPairing: pairing,
                                   target: AssistantIdentity(id: row.id, generation: row.generation, key: key), device: device)
    }

    /// Main also proves that the published stamp is the one of its store now.
    static func authenticated<T>(_ main: PhoneMainMembership, computer: LinkPublicKey, phone: LinkPublicKey,
                                 pairing: Int64, wipe: Int64, local: Bool,
                                 _ body: (PhoneMainMembership.Record) throws -> T) throws -> T {
        try File.directory(main.root)
        let lock = try File.lock(main.lockURL)
        defer { lock.release() }
        let store = try main.storeLock.map { try File.lock($0) }
        defer { store?.release() }
        guard var record = try main.record(), record.computer == computer.hex,
              record.epoch == (try File.epoch(main.root)), try main.belongs(record) else { throw Denied() }
        if local {
            // After a settings save the record follows within a moment.
            guard try main.identity.verified(computer) == record.stamp else { throw Denied(busy: true) }
        }
        let live = try main.committed(computer)
        try record.reconcile(live, adding: false)
        guard pairing > 0, live.active[phone] == pairing, live.wipe == wipe,
              record.active[phone.hex] == pairing, record.exits["\(phone.hex).\(pairing)"] == nil else { throw Denied() }
        return try body(record)
    }

    func authorized<T>(_ main: PhoneMainMembership, local: Bool, _ body: () throws -> T) throws -> T {
        try Self.authenticated(main, computer: operation.computer, phone: phone, pairing: pairing, wipe: wipe, local: local) {
            guard $0.identity == journal, case .enroll(let device) = operation.action,
                  $0.active[device.hex] == nil else { throw Denied() }
            return try body()
        }
    }

    func matches(_ owners: PhoneEnrollmentOwners, _ pair: PhoneEnrollmentOwners.Pair) -> Bool {
        operation.target.id == owners.profile && operation.target.generation == owners.generation &&
            operation.revision == pair.revision
    }
}

/// A connection pins the pending document itself. A later offer, redemption,
/// reset, replaced settings store or relay change invalidates this handoff.
/// No key material or offer bytes are included in this fingerprint.
struct PhoneEnrollmentEvidence: Sendable {
    let owners: PhoneEnrollmentOwners
    let pair: PhoneEnrollmentOwners.Pair
    let intent: PhoneEnrollmentIntent
    let extraIdentity: PhonePublicIdentity
    let main: PhoneMainMembership

    func fingerprint(for key: LinkPublicKey) throws -> String {
        let root = owners.extra.data
        let stamp = try extraIdentity.stamp()
        let files = [LinkFile.pairings.rawValue, PhoneLinkDisk.relaysFileName, "phone-membership-pin"]
        var parts = [pair.seal, intent.json.encoded(), stamp, key.hex, try PhonePrivateFile.epoch(root)]
        for file in files {
            guard let data = try PhonePrivateFile.read(root.appendingPathComponent(file)), !data.isEmpty,
                  let text = String(data: data, encoding: .utf8) else { throw PhonePrivateFile.Unknown() }
            parts.append(SettingsDigest.of(text))
        }
        guard try extraIdentity.stamp() == stamp else { throw PhonePrivateFile.Unknown(busy: true) }
        return SettingsDigest.of(parts.joined(separator: "/"))
    }

    /// Called off the conversation actor, including at the final relay
    /// handoff. No waiting for a peer or transmission under a file lock.
    func check(_ key: LinkPublicKey, proof: String, socket: Int32? = nil) throws {
        guard intent.matches(owners, pair) else { throw PhonePrivateFile.Unknown() }
        _ = try intent.resolve(key)
        let lock = try PhonePrivateFile.lock(AssistantRegistry.Paths(root: owners.registry).lock)
        defer { lock.release() }
        try intent.authorized(main, local: owners.localMain) {
            let store = try owners.testLease == nil ? PhonePrivateFile.lock(owners.extra.config.appendingPathComponent("secrets.lock")) : nil
            defer { store?.release() }
            try owners.check(pair, socket: socket)
            // One of these files was saved since, for example with a phone's
            // message. This grant is void, but nothing was refused: the next
            // try looks at everything again.
            guard try fingerprint(for: key) == proof else { throw PhonePrivateFile.Unknown(busy: true) }
        }
    }
}

/// An off-actor transition runs on a value copy of the live link. During
/// this synchronous scope, Link's authority and storage callbacks use only
/// the locked view and this private result slot. No actor state is mutated.
final class PhoneGrantWrite: @unchecked Sendable {
    @TaskLocal static var active: PhoneGrantWrite?
    let scope: PhoneAuthorityScope
    let authority: DelegationAuthority
    let validate: () throws -> Void
    var saved: Data?

    init(scope: PhoneAuthorityScope, authority: DelegationAuthority, validate: @escaping () throws -> Void = {}) {
        self.scope = scope
        self.authority = authority
        self.validate = validate
    }
}

/// Physical, selected-profile state only. Neither a provider overlay nor
/// the absence of an entire settings file proves the absence of a Link key.
struct PhonePhysicalStore {
    let key: LinkSecretKey?
    let stamp: String
    let name: String
    let enabled: String?

    static func readOwn(_ identity: PhonePublicIdentity) throws -> Self {
        let stamp = try identity.stamp()
        guard let data = try PhonePrivateFile.read(StoragePaths.configRoot.appendingPathComponent("secrets.json")),
              try LinkJSON.parse(bytes: Array(data), maximumBytes: PhonePrivateFile.limit).members != nil,
              let raw = try? JSONDecoder().decode([String: String].self, from: data), !raw.isEmpty
        else { throw PhonePrivateFile.Unknown() }
        // Saved while it was read: that says nothing about the key.
        guard try identity.stamp() == stamp else { throw PhonePrivateFile.Unknown(busy: true) }
        return try Self(key: raw[KeychainHelper.phoneLinkKeyKey].map { try LinkSecretKey(hex: $0) },
                        stamp: stamp, name: AssistantName.current { raw[$0] }, enabled: raw[KeychainHelper.phoneAppEnabledKey])
    }

    static var linkFiles: [String] {
        LinkFile.allCases.map(\.rawValue) + PhoneSideFiles.all + [
            PhoneLinkDisk.relaysFileName, PhoneLinkConfirmations.fileName, PhoneBlobs.recordsFileName,
            PhoneExtraMembership.pinName, PhoneBlobs.filesDirectoryName, PhoneMainMembership.documentName
        ]
    }

    /// Asked without a key: is there really no phone? Either there never
    /// was one and none of these files, or a reset of the phone link is
    /// finished (its value is returned). What a finished reset leaves names
    /// no phone that could still connect. Throws for a reset that did not
    /// finish or can't be read.
    static func lastReset(in root: URL, also names: [String] = []) throws -> String? {
        let epoch = try PhonePrivateFile.epoch(root)
        let left = [PhoneBlobs.recordsFileName, PhoneBlobs.filesDirectoryName, PhoneMainMembership.documentName] + names
        for name in linkFiles + names where epoch == PhoneLinkEpoch.none || !left.contains(name) {
            guard try PhonePrivateFile.info(root.appendingPathComponent(name)) == nil else { throw PhonePrivateFile.Unknown() }
        }
        return epoch == PhoneLinkEpoch.none ? nil : epoch
    }
}

struct PhoneEnrollmentExtra: Sendable {
    typealias File = PhonePrivateFile
    typealias Denied = PhonePrivateFile.Unknown
    let source: PhoneExtraMembership
    let disk: PhoneLinkDisk
    let keys: PhoneLinkKeyStore
    let clock: PhoneLinkClock
    let configuration: PhoneLinkService.Configuration
    let defaults: [String]
    let name: String
    let running: LinkPublicKey?
    var observedPairings: Data? = nil

    struct Proposal: Sendable {
        let key: LinkSecretKey
        let stamp: String?
        let relays: [String]
        let epoch: String
    }

    private func empty() throws {
        for name in PhonePhysicalStore.linkFiles {
            guard try File.info(source.root.appendingPathComponent(name)) == nil,
                  case .absent = disk.read(name) else { throw Denied() }
        }
    }

    /// Absence of the entire settings document, an empty key field and a
    /// damaged/ambiguous document are all unknown. Never consult a merged
    /// provider view to decide whether this assistant has a phone key.
    private func stored() throws -> (LinkSecretKey?, String?) {
        guard let config = source.config else {
            switch keys.load() {
            case .absent: return (nil, nil)
            case .value(let key): return (key, nil)
            case .unreadable: throw Denied()
            }
        }
        guard configuration.production, AssistantProfile.isExtra, config.path == StoragePaths.configRoot.path,
              source.profile == AssistantProfile.selectedName, source.root.path == StoragePaths.dataRoot.path else { throw Denied() }
        let stored = try PhonePhysicalStore.readOwn(source.identity)
        guard PhoneExperiment.isEnabled() else { throw Denied() }
        if let value = stored.enabled {
            guard let enabled = PhoneAppSwitch.parse(value),
                  PhoneAppSwitch.forced(ProcessInfo.processInfo.environment) ?? enabled else { throw Denied() }
        }
        return (stored.key, stored.stamp)
    }

    func readiness() throws -> LinkPublicKey? {
        guard source.root.path == disk.directory.path else { throw Denied() }
        try File.directory(source.root)
        let (found, _) = try stored()
        guard found?.publicKey == running else { throw Denied() }
        _ = try File.epoch(source.root)
        if let running {
            guard try File.read(source.root.appendingPathComponent(LinkFile.pairings.rawValue)) == observedPairings,
                  try File.info(source.root.appendingPathComponent(LinkFile.receipts.rawValue)) != nil else { throw Denied() }
            _ = try File.info(source.root.appendingPathComponent(LinkFile.outbox.rawValue))
            guard let recovered = PhoneLinkRecovery.recover(assistant: running, directory: source.root),
                  recovered.devices.allSatisfy({ recovered.covered.contains($0.key.hex) }) else { throw Denied() }
            if case .absent = try checkedRelays(), observedPairings != nil { throw Denied() }
        } else { try empty() }
        return running
    }

    func propose(_ intent: PhoneEnrollmentIntent) throws -> Proposal {
        let (existing, stamp) = try stored()
        guard existing?.publicKey == running, intent.operation.target.key == running
        else { throw Denied() }
        if existing == nil { try empty() }
        var entropy = SystemEntropy()
        let key = existing ?? LinkSecretKey.generate(entropy: &entropy)
        _ = try intent.resolve(key.publicKey)
        let relays: [String]
        switch try checkedRelays() {
        case .absent: relays = defaults
        case .unreadable: throw Denied()
        case .value(let list): relays = list
        }
        let probe = try PairingOffer(assistant: key.publicKey, relays: relays,
                                     secret: Array(repeating: 0, count: PairingOffer.secretBytes),
                                     name: name, expiresAt: clock.now().seconds + PairingOffer.lifetimeSeconds)
        guard relays.compactMap({ configuration.endpoint($0)?.text }) == probe.relays else { throw Denied() }
        _ = try probe.payload()
        return Proposal(key: key, stamp: stamp, relays: relays, epoch: try File.epoch(source.root))
    }

    private func checkedRelays() throws -> PhoneLinkStored<[String]> {
        let url = source.root.appendingPathComponent(PhoneLinkDisk.relaysFileName)
        let bytes = try File.read(url, limit: 65536)
        switch (bytes, disk.loadRelays()) {
        case (nil, .absent): return .absent
        case (.some(let bytes), .value(let list)):
            guard try JSONDecoder().decode([String].self, from: bytes) == list,
                  try File.read(url, limit: 65536) == bytes else { throw Denied() }
            return .value(list)
        default: throw Denied()
        }
    }

    /// The caller holds registry and main membership admission. Verify
    /// absence again inside the extra writer's compare-and-set.
    func provision(_ proposal: Proposal, current: () -> Bool) throws {
        let (existing, stamp) = try stored()
        guard existing?.publicKey == running, stamp == proposal.stamp,
              try File.epoch(source.root) == proposal.epoch, current() else { throw Denied() }
        if let existing {
            guard existing.publicKey == proposal.key.publicKey else { throw Denied() }
            return
        }
        try empty()
        if let stamp {
            try KeychainHelper.installFirstPhoneKey(LinkHex.encode(proposal.key.secretBytes()), stamp: stamp) {
                current() && (try? self.empty()) != nil
            }
        } else {
            guard !configuration.production, case .absent = keys.load(), current() else { throw Denied() }
            try keys.save(proposal.key)
        }
        _ = try source.identity.verified(proposal.key.publicKey)
    }
}

extension PhoneEnrollmentExtra {
    struct Issued {
        let link: AssistantLink
        let scope: PhoneAuthorityScope
        let saved: Data
        let offer: PairingOffer
        let association: LinkAssociation
        let proof: String
    }

    /// Keep a private value copy until the pending transition is durable.
    /// The publication lock is the same nonblocking exclusion Link's live
    /// pairing writer uses. A concurrent Link step invalidates the copy.
    func issueGrant(_ proposal: Proposal, evidence: PhoneEnrollmentEvidence, previous: AssistantLink?,
                    scope: PhoneAuthorityScope?, observed: Data?, current: @escaping () -> Bool) throws -> Issued {
        let key = proposal.key.publicKey
        let intent = evidence.intent
        let association = try intent.resolve(key)
        try evidence.owners.check(evidence.pair)
        let registry = try File.lock(AssistantRegistry.Paths(root: source.main.registry).lock)
        defer { registry.release() }
        guard current(), intent.matches(evidence.owners, evidence.pair) else { throw Denied() }
        guard UpgradeAuthority.publication.try() else { throw Denied(busy: true) }
        defer { UpgradeAuthority.publication.unlock() }
        try intent.authorized(source.main, local: false) {
            try evidence.owners.check(evidence.pair)
            try provision(proposal) {
                current() && (try? evidence.owners.check(evidence.pair)) != nil &&
                    (try? File.epoch(source.root)) == proposal.epoch
            }
        }
        let decision = scope ?? PhoneAuthorityScope(source: source, key: key)
        var link: AssistantLink
        if let previous {
            guard decision.key == key, previous.currentPhase == .ready, observed == observedPairings,
                  try File.read(source.root.appendingPathComponent(LinkFile.pairings.rawValue)) == observed,
                  try File.info(source.root.appendingPathComponent(LinkFile.receipts.rawValue)) != nil else { throw Denied() }
            link = previous
        } else {
            guard running == nil, current() else { throw Denied() }
            try empty()
            let storage = PhoneLinkStorage(disk: disk, publicKey: key, observer: decision)
            link = AssistantLink(assistant: key, storage: storage, authority: { decision.resolve() })
            guard link.beginRecovery().isEmpty, link.currentPhase == .recovering else { throw Denied() }
            var entropy = SystemEntropy()
            guard link.finishRecovery([], now: clock.now(), entropy: &entropy).isEmpty,
                  link.currentPhase == .ready else { throw Denied() }
        }
        guard current(), try File.epoch(source.root) == proposal.epoch,
              try File.read(source.root.appendingPathComponent(LinkFile.pairings.rawValue)) == observed else { throw Denied() }
        let view = try source.view(key: key, issuing: association, canBind: link.delegatedAssociations.isEmpty)
        defer { withExtendedLifetime(view) {} }
        guard view.record.identity == intent.journal, view.authority.main.wipe == intent.wipe,
              view.authority.allows(association), current() else { throw Denied() }
        let stamp = try source.identity.verified(key)
        let work = PhoneGrantWrite(scope: decision, authority: view.authority) {
            try evidence.owners.check(evidence.pair)
            guard try source.identity.stamp() == stamp, try File.epoch(source.root) == proposal.epoch,
                  try File.read(source.pin, limit: 32) == view.binding,
                  try File.read(source.root.appendingPathComponent(LinkFile.pairings.rawValue)) == observed,
                  case .value(let relays) = try checkedRelays(), relays == proposal.relays, current() else { throw Denied() }
        }
        return try PhoneGrantWrite.$active.withValue(work) {
            guard !link.knows(association.device, now: clock.now()) else { throw Denied() }
            switch try checkedRelays() {
            case .absent:
                guard observed == nil, link.devices.isEmpty, link.delegatedAssociations.isEmpty,
                      proposal.relays == defaults, current() else { throw Denied() }
                try disk.saveRelays(proposal.relays)
            case .value(let list):
                guard list == proposal.relays else { throw Denied() }
            case .unreadable: throw Denied()
            }
            guard current(), try File.read(source.root.appendingPathComponent(LinkFile.pairings.rawValue)) == observed
            else { throw Denied() }
            var entropy = SystemEntropy()
            try evidence.owners.check(evidence.pair)
            let offer = try PhoneLinkService.issueGrant(&link, association, relays: proposal.relays, name: name,
                                                        now: clock.now(), entropy: &entropy)
            guard let saved = work.saved, current(),
                  try File.read(source.root.appendingPathComponent(LinkFile.pairings.rawValue)) == saved,
                  link.canPublish(offer, for: association, now: clock.now()) else { throw Denied() }
            return Issued(link: link, scope: decision, saved: saved, offer: offer, association: association,
                          proof: try evidence.fingerprint(for: key))
        }
    }

    func publishGrant(_ issued: Issued, evidence: PhoneEnrollmentEvidence, current: () -> Bool) throws -> PairingOffer {
        let key = issued.offer.assistant
        let view = try source.view(key: key)
        defer { withExtendedLifetime(view) {} }
        guard current(), view.record.identity == evidence.intent.journal, view.authority.main.wipe == evidence.intent.wipe,
              try evidence.fingerprint(for: key) == issued.proof,
              try File.read(source.root.appendingPathComponent(LinkFile.pairings.rawValue)) == issued.saved,
              case .value(let saved) = try checkedRelays(), saved.count == issued.offer.relays.count,
              saved.compactMap({ configuration.endpoint($0)?.text }) == issued.offer.relays else { throw Denied() }
        let work = PhoneGrantWrite(scope: issued.scope, authority: view.authority)
        return try PhoneGrantWrite.$active.withValue(work) {
            var result: PairingOffer?
            guard PhoneLinkService.publishGrant(issued.link, issued.offer, for: issued.association, now: clock.now(),
                                               current: current, enqueue: { result = $0 }),
                  let result else { throw Denied() }
            return result
        }
    }
}
