import BrigliaLink
import Foundation

/// The settings journal and the machine reservation must describe the
/// same decision. Neither a transport id nor a listing goes into either.
struct PhonePickerBinding: Codable, Equatable, Sendable {
    let proof: PhonePickerOwner.Proof
    let installation: String

    var valid: Bool {
        UpgradeGeneration.hex(proof.fingerprint, length: 64) && UpgradeGeneration.hex(installation, length: 64)
    }
}

struct PhonePickerReservation: Sendable {
    private typealias Store = PhoneOperationStore
    private typealias Denied = PhonePrivateFile.Unknown
    let id: String
    let binding: PhonePickerBinding
    let intent: PickerIntent
    private let key: PhoneEnrollmentKey
    private let entry: PhoneOperationStore.Entry

    init(_ intent: PickerIntent) throws {
        guard let binding = intent.phone, binding.valid, let op = intent.operation, let id = intent.receiptID(for: op),
              case .phone(let device, _, let generation, _, _, _) = intent.authority else { throw Denied() }
        self.id = id
        self.intent = intent
        self.binding = binding
        let key = try PhoneEnrollmentKey(caller: LinkPublicKey(hex: device), pairing: generation,
            computer: op.computer, operationID: op.operationID, contents: Data(intent.body.utf8))
        self.key = key
        let logical = try PhoneOperationGuard.Binding(key, computer: op.computer)
        let fields = ["phone-picker-journal-v1", id, binding.proof.fingerprint, binding.installation]
        let scope = RuntimeFS.sha256(Data(LinkJSON.array(fields.map(LinkJSON.string)).encoded().utf8))
        entry = .init(slot: logical.slot, body: logical.body, scope: scope, state: .journal)
    }

    /// The guard owns the cross-action namespace. An interrupted first
    /// reservation without a settings record is never carried out later.
    @MainActor func reserve(_ operations: PhoneOperationGuard, for write: PhonePickerWrite,
                           context: PhoneRequestContext, begins: () -> Void,
                           current: () -> Bool) throws -> PhoneOperationGuard.Admission {
        guard write.reservation.entry.json == entry.json,
              write.owner.access.phoneContext?.validity === context.validity,
              let ticket = operations.store.activation, operations.computer == key.computer,
              key.caller == context.device, key.pairing == context.pairingGeneration,
              RuntimeFS.sha256(ticket.seal) == binding.installation else { throw Denied() }
        try ticket.require(key, context)
        return try operations.store.update(entry.slot, current: current) { saved in
            begins()
            guard let saved else {
                write.noted = true
                return (.first, entry)
            }
            guard saved.body == entry.body else { return (.conflict, nil) }
            guard saved.json == entry.json else { return (.uncertain, nil) }
            // Its own, from a try that a file in use cut off, is no retry.
            return (write.noted ? .first : .retry, nil)
        }
    }

    /// Read-only after restart. No synthetic request, activation, provision,
    /// repair or second reservation. Check the same ready seal and confirmed
    /// page as at admission. All readers are nonblocking. Acquire these
    /// before publication, secrets, membership and the pending document.
    func withReservation<T>(root: URL, configuration: URL,
                            _ body: (borrowing Verifier) throws -> T) throws -> T {
        let base = try Store.openRoot(root)
        let config = try Store.openRoot(configuration)
        let machine = try UpgradeIntentStore.live.child(base, "machine", create: false)
        let upgrade = try UpgradeIntentStore.live.child(machine, "upgrade", create: false)
        let directory = try UpgradeIntentStore.live.child(machine, Store.folder, create: false)
        for dir in [machine, upgrade, directory] {
            try Store.privateDirectory(dir)
            dir.requireSingleLink = true
        }
        let paths = UpgradeBarrier.Paths(root: root.appendingPathComponent("machine/upgrade", isDirectory: true))
        func reader(_ url: URL, _ parent: HostDir) throws -> ProfileFileLock {
            guard case .acquired(let lock) = UpgradeFiles.take(url, in: parent, waitSeconds: 0,
                                                               create: false, shared: true) else { throw Denied() }
            return lock
        }
        let gate = try reader(paths.lock, upgrade)
        defer { gate.release() }
        let replacement = try reader(MemoryReplacementLock.url, base)
        defer { replacement.release() }
        let mutex = try reader(root.appendingPathComponent("machine").appendingPathComponent(Store.mutex), machine)
        defer { mutex.release() }
        let files = Store.Files(machine: machine, directory: directory, replacement: replacement, lock: mutex, witness: base)
        let verifier = Verifier(reservation: self, files: files, config: config, base: base, upgrade: upgrade,
                                paths: paths, gate: gate)
        try verifier.check()
        return try body(verifier)
    }

    /// Borrowed only while the reservation's three readers are held.
    struct Verifier: ~Copyable {
        fileprivate let reservation: PhonePickerReservation
        fileprivate let files: PhoneOperationStore.Files
        fileprivate let config, base, upgrade: HostDir
        fileprivate let paths: UpgradeBarrier.Paths
        fileprivate let gate: ProfileFileLock

        func check() throws {
            try Task.checkCancellation()
            try files.verify()
            let machine = files.machine, directory = files.directory
            let replacement = files.replacement, mutex = files.lock
            let binding = reservation.binding, entry = reservation.entry
            for dir in [config, base, upgrade] { try Store.privateDirectory(dir) }
            for lock in [gate, replacement, mutex] { _ = try Store.checkedLock(lock) }
            let seal = try Store.record("ready")
            guard RuntimeFS.sha256(seal) == binding.installation,
                  try Store.read(Store.installation, in: config) == seal, config.flush(),
                  try Store.read(Store.mutex, in: machine) == Store.record("mutex"),
                  try Store.info(paths.journal.lastPathComponent, in: upgrade) == nil,
                  UpgradeBarrier.current(paths)?.isActive != true else { throw Denied() }
            let (index, heads) = try files.checkedIndex(recover: false, current: { !Task.isCancelled })
            let prefix = String(entry.slot.prefix(2))
            guard try files.load(Store.confirmed, in: base) == Data(RuntimeFS.sha256(index).utf8),
                  let number = Int(prefix, radix: 16), let bytes = try files.load(prefix + ".json"),
                  RuntimeFS.sha256(bytes) == heads[number],
                  let page = try Store.decode(bytes).arrayValue, page.count == 3, page[0] == .string(prefix),
                  let parent = page[1].stringValue, parent == Store.allocated || UpgradeGeneration.hex(parent, length: 64),
                  let rows = page[2].arrayValue, (1...Store.capacity).contains(rows.count) else { throw Denied() }
            var last = ""
            var found = false
            for row in rows {
                let item = try Store.Entry.parse(row)
                guard item.slot.hasPrefix(prefix), item.slot > last else { throw Denied() }
                last = item.slot
                if item.json == entry.json { found = true }
            }
            guard found else { throw Denied() }
        }
    }
}
