import Foundation

// The laboratory of the protocol checks (stage S3): an assistant end, phone
// ends and fake relays in memory, with a host on each end that does what
// the CLI and the app will do (store carriers, run effects, answer
// lookups), a clock that only moves when told, and files that can fail or
// "crash" at any chosen save. Nothing here is reachable from the public API.

extension AssistantLink {
    /// For the checks: the device at `index`, or one with every number at
    /// -1 when there is none, so that a check fails instead of trapping.
    func device(_ index: Int) -> LinkDevice {
        if devices.indices.contains(index) { return devices[index] }
        return LinkDevice(
            key: LinkEnvelope.probeKey, name: "", pairedAt: -1, pairingGeneration: -1, counter: -1, acknowledged: -1, floor: -1,
            cutoff: -1, wipeAcknowledged: -1)
    }
}

/// The files of one end, in memory. Every save, of a link file or of the
/// host's own store, is one persistence point.
final class LabDisk {
    enum Fault {
        /// The save fails and the file is unchanged.
        case before
        /// The save fails after it replaced the file.
        case after
    }

    struct Failed: Error {}

    var files: [LinkFile: [UInt8]] = [:]
    var unreadable: Set<LinkFile> = []
    /// Persistence points passed so far.
    var points = 0
    /// The process dies at this point.
    var crashAt: Int?
    var crashFault = Fault.before
    var dead = false
    /// One-off failures of a link file's next save.
    var failNext: [(file: LinkFile, fault: Fault)] = []
    /// Every file saved, in order (for the checks on commit order).
    var order: [LinkFile] = []

    private func pass() -> Fault? {
        points += 1
        guard points == crashAt else { return nil }
        dead = true
        return crashFault
    }

    func store(_ file: LinkFile, _ bytes: [UInt8]) throws {
        if dead { throw Failed() }
        if let fault = pass() {
            if fault == .after { files[file] = bytes }
            throw Failed()
        }
        if let index = failNext.firstIndex(where: { $0.file == file }) {
            if failNext[index].fault == .after { files[file] = bytes }
            failNext.remove(at: index)
            throw Failed()
        }
        files[file] = bytes
        order.append(file)
    }

    /// A save of the host's own store. False: the process died here.
    func hostSave(_ apply: () -> Void) -> Bool {
        if dead { return false }
        if let fault = pass() {
            if fault == .after { apply() }
            return false
        }
        apply()
        return true
    }

    func text(_ file: LinkFile) -> String {
        String(decoding: files[file] ?? [], as: UTF8.self)
    }
}

struct LabStorage: LinkStorage {
    let disk: LabDisk

    func load(_ file: LinkFile) -> LinkStored {
        if disk.unreadable.contains(file) { return .unreadable }
        return disk.files[file].map { .bytes($0) } ?? .absent
    }

    mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws {
        try disk.store(file, bytes)
    }
}

/// The assistant end with its host.
final class LabAssistant {
    let secret: LinkSecretKey
    let disk = LabDisk()
    var machine: AssistantLink
    var intake = LinkIntake()

    // The host's stores: they survive a restart.
    /// Carrier id → how the item was accepted.
    var history: [String: ItemOutcome] = [:]
    /// The texts accepted, in order.
    var texts: [String] = []
    var historyUnreadable = false
    /// Request id → how often its effect ran.
    var effectRuns: [String: Int] = [:]

    // Scripting.
    /// Outcomes for the next carrier saves, instead of saving.
    var carrierScript: [CarrierOutcome] = []
    /// When the script says "uncertain": the carrier is in fact stored.
    var uncertainStores = false
    var holdCarriers = false
    var holdRequests = false
    var held: [InboundItem] = []

    // What was seen.
    var counted: [LinkCounter] = []
    var processed: [InboundItem] = []
    var notices: [ControlMessage] = []
    var paired: [LinkDevice] = []
    var unpaired: [String] = []
    var lookups = 0
    var transmitted: [Transmission] = []
    /// (Stage S11) While set, what the assistant receives is handed over as
    /// backlog (`live: false`): a relay's stored events served again.
    var backlog = false
    /// Called when an item is handed over, before the host touches it.
    var watch: (InboundItem) -> Void = { _ in }

    init(label: String) {
        secret = CheckKeys.secret(label)
        machine = AssistantLink(assistant: secret.publicKey, storage: LabStorage(disk: disk))
    }

    func count(_ counter: LinkCounter) -> Int { counted.filter { $0 == counter }.count }

    func lookup(_ carrierID: String) -> LookupResult {
        if historyUnreadable { return .unreadable }
        return history[carrierID].map { .found($0) } ?? .absent
    }

    /// Start, or start again after a crash: recovery, with the host's
    /// answers to the lookups, before anything else.
    func start(_ lab: Lab) {
        disk.dead = false
        disk.crashAt = nil
        machine = AssistantLink(assistant: secret.publicKey, storage: LabStorage(disk: disk))
        intake = LinkIntake()
        held = []
        let lookups = machine.beginRecovery()
        let results = lookups.map { ($0.receipt, lookup($0.carrierID)) }
        run(machine.finishRecovery(results, now: lab.now, entropy: &lab.entropy), lab)
    }

    func incoming(_ wrap: NostrEvent, _ lab: Lab) {
        let now = lab.now
        let machine = self.machine
        guard case .opened(let opened) = intake.take(wrap, recipient: secret, now: now, admits: { machine.admitsSigner($0, now: now) }) else { return }
        run(self.machine.receive(opened, now: lab.now, live: !backlog, entropy: &lab.entropy), lab)
    }

    /// Without the wrap: what the door would have handed over.
    func incoming(opened: LinkIntake.Opened, _ lab: Lab) {
        guard machine.admitsSigner(opened.signer, now: lab.now) else { return }
        run(machine.receive(opened, now: lab.now, live: !backlog, entropy: &lab.entropy), lab)
    }

    func run(_ effects: [AssistantEffect], _ lab: Lab) {
        var queue = effects
        while !queue.isEmpty, !disk.dead {
            switch queue.removeFirst() {
            case .transmit(let transmission):
                transmitted.append(transmission)
                lab.publish(transmission, author: secret, from: 0)
            case .process(let item):
                processed.append(item)
                watch(item)
                queue += handle(item, lab)
            case .lookup(let lookup):
                lookups += 1
                queue += machine.lookupResult(lookup.receipt, self.lookup(lookup.carrierID), now: lab.now)
            case .notice(_, let message):
                notices.append(message)
            case .paired(let device):
                paired.append(device)
            case .unpaired(let key):
                unpaired.append(key.hex)
            case .counted(let counter):
                counted.append(counter)
            }
        }
    }

    private func handle(_ item: InboundItem, _ lab: Lab) -> [AssistantEffect] {
        switch item.kind {
        case .chat(let text):
            if Array(text.utf8).starts(with: Array("signin:".utf8)), !item.receipts.isEmpty {
                // A sign-in address: an effect, not a carrier.
                guard (try? machine.beginEffect(item)) != nil else { return [] }
                guard disk.hostSave({ self.effectRuns[item.itemID, default: 0] += 1 }) else { return [] }
                return machine.finishEffect(item, outcome: .signIn, now: lab.now, entropy: &lab.entropy)
            }
            return carrier(item, text, lab)
        case .file(let description, _):
            return carrier(item, "file " + description.url, lab)
        case .inlineFile(let description, let data, _):
            return carrier(item, "inline " + description.encryptedSHA256 + " " + String(data.utf8.count), lab)
        case .request(let message):
            if item.requestClass == .inquiry || item.requestClass == .secretInquiry {
                guard let reply = try? ControlMessage(.state, [
                    .text("id", item.itemID), .number("v", 1), .init("sections", .object([])),
                ]) else { return [] }
                return (try? machine.unnumbered(reply, to: item.device, now: lab.now)) ?? []
            }
            if holdRequests {
                held.append(item)
                return []
            }
            return finish(item, lab, running: message.type)
        }
    }

    private func carrier(_ item: InboundItem, _ text: String, _ lab: Lab) -> [AssistantEffect] {
        guard let id = item.carrierID else { return [] }
        if holdCarriers {
            held.append(item)
            return []
        }
        if !carrierScript.isEmpty {
            let scripted = carrierScript.removeFirst()
            if scripted == .uncertain, uncertainStores {
                history[id] = .message
                texts.append(text)
            }
            return machine.carrierOutcome(item, scripted, now: lab.now)
        }
        if let stored = history[id] { return machine.carrierOutcome(item, .saved(stored), now: lab.now) }
        guard disk.hostSave({
            self.history[id] = .message
            self.texts.append(text)
        }) else { return [] }
        return machine.carrierOutcome(item, .saved(.message), now: lab.now)
    }

    /// Runs the effect of a request and ends it with its reply.
    func finish(_ item: InboundItem, _ lab: Lab, running type: ControlType) -> [AssistantEffect] {
        guard disk.hostSave({ self.effectRuns[item.itemID, default: 0] += 1 }) else { return [] }
        let outcome = ItemOutcome.result(ok: true, code: "done")
        if !item.receipts.isEmpty {
            let reply = try? ControlMessage(.result, [
                .text("id", item.itemID), .flag("ok", true), .text("code", "done"),
                .init("lines", .array([.string("ran " + type.rawValue)])),
            ])
            return machine.finishEffect(item, outcome: outcome, reply: reply, now: lab.now, entropy: &lab.entropy)
        }
        let reply = try? ControlMessage(.providerResult, [
            .text("id", item.itemID), .flag("ok", true), .text("code", "done"), .text("status", "applied"),
        ])
        return machine.finishRequest(item, outcome: outcome, reply: reply, now: lab.now, entropy: &lab.entropy)
    }

    /// Ends everything that was held.
    func release(_ lab: Lab) {
        let waiting = held
        held = []
        holdCarriers = false
        holdRequests = false
        for item in waiting where !disk.dead { run(handle(item, lab), lab) }
    }
}

/// A phone end with its app.
final class LabPhone {
    var secret: LinkSecretKey
    let disk = LabDisk()
    var machine: PhoneLink
    var intake = LinkIntake()

    /// The app's chat store: number → text. Storing a number twice
    /// changes nothing.
    var chat: [Int64: String] = [:]
    /// Every entry handed over, in order.
    var shown: [(number: Int64, text: String, role: LinkEnvelope.Role?, origin: String?)] = []
    var outcomes: [(itemID: String, state: String)] = []
    var notices: [ControlMessage] = []
    var erased = 0
    /// The app was told to erase and did not get to it.
    var holdErase = false
    var eraseAsked = 0
    /// Called when the app is told to erase, before it does.
    var beforeErase: () -> Void = {}
    var lost: [Int64] = []
    /// (Stage S11) The relay sets the phone adopted, in order.
    var adoptedRelays: [[String]] = []
    /// (Stage S11) While set, an entry is shown and not stored (the app has
    /// not saved it yet); its number waits in `unstored`.
    var holdStores = false
    var unstored: [Int64] = []
    var pairedCount = 0
    var unpairedCount = 0
    var counted: [LinkCounter] = []
    var transmitted: [Transmission] = []

    init(label: String) {
        secret = CheckKeys.secret(label)
        machine = PhoneLink(device: secret.publicKey, storage: LabStorage(disk: disk))
        machine.start()
    }

    var key: LinkPublicKey { secret.publicKey }

    /// The app makes a new key, as it does for every pairing, over the
    /// same files. Returns what the link says at its start.
    func newKey(label: String) -> [PhoneEffect] {
        secret = CheckKeys.secret(label)
        machine = PhoneLink(device: secret.publicKey, storage: LabStorage(disk: disk))
        intake = LinkIntake()
        return machine.start()
    }

    func count(_ counter: LinkCounter) -> Int { counted.filter { $0 == counter }.count }
    func states(of itemID: String) -> [String] { outcomes.filter { $0.itemID == itemID }.map { $0.state } }
    /// The texts in the app's store, in number order.
    var stored: [String] { chat.sorted { $0.key < $1.key }.map { $0.value } }

    func start(_ lab: Lab) {
        disk.dead = false
        disk.crashAt = nil
        machine = PhoneLink(device: secret.publicKey, storage: LabStorage(disk: disk))
        // The app starts: erasing it owes comes first (and opens the
        // session itself when it is done); otherwise it opens a session.
        let owed = machine.start()
        intake = LinkIntake()
        run(owed.isEmpty ? machine.beginSession(now: lab.now, entropy: &lab.entropy) : owed, lab)
    }

    func incoming(_ wrap: NostrEvent, _ lab: Lab) {
        let machine = self.machine
        guard case .opened(let opened) = intake.take(wrap, recipient: secret, now: lab.now, admits: { machine.admitsSigner($0) }) else { return }
        run(self.machine.receive(opened, now: lab.now, entropy: &lab.entropy), lab)
    }

    func incoming(opened: LinkIntake.Opened, _ lab: Lab) {
        guard machine.admitsSigner(opened.signer) else { return }
        run(machine.receive(opened, now: lab.now, entropy: &lab.entropy), lab)
    }

    static func text(of body: LinkEnvelope.Body) -> String {
        switch body {
        case .chat(let text): return text
        case .file(let description): return "file " + description.url
        case .inlineFile(let description, let data): return "inline " + description.encryptedSHA256 + " " + String(data.utf8.count)
        case .control(let message): return message.encoded()
        }
    }

    func run(_ effects: [PhoneEffect], _ lab: Lab) {
        var queue = effects
        while !queue.isEmpty, !disk.dead {
            switch queue.removeFirst() {
            case .transmit(let transmission):
                transmitted.append(transmission)
                lab.publish(transmission, author: secret, from: lab.endpoint(of: self))
            case .show(let entry):
                let text = LabPhone.text(of: entry.body)
                shown.append((entry.number, text, entry.role, entry.originDevice))
                guard disk.hostSave({ self.chat[entry.number] = text }) else { return }
                if holdStores { unstored.append(entry.number); continue }
                queue += (try? machine.stored(through: entry.number, now: lab.now)) ?? []
            case .outcome(let itemID, let state, _, _, _):
                outcomes.append((itemID, state))
            case .erase(let assistant):
                eraseAsked += 1
                beforeErase()
                if holdErase { continue }
                // The app erases its chat, durably, and only then says so.
                guard disk.hostSave({
                    self.erased += 1
                    self.chat = [:]
                }) else { return }
                queue += machine.erased(assistant, now: lab.now, entropy: &lab.entropy)
            case .lost(let through):
                lost.append(through)
            case .paired:
                pairedCount += 1
            case .unpaired:
                unpairedCount += 1
            case .notice(let message):
                notices.append(message)
            case .counted(let counter):
                counted.append(counter)
            case .relaysChanged(let set):
                adoptedRelays.append(set)
            }
        }
    }
}

/// The ends, the relays between them, and the clock.
final class Lab {
    struct Line {
        var client: Int
        var session: RelaySession
    }

    var now = LinkTime(seconds: 1_800_000_000)
    var entropy: ScriptedEntropy
    var relays: [FakeRelay]
    let assistant: LabAssistant
    var phones: [LabPhone] = []
    /// [end][relay]: end 0 is the assistant, 1… the phones.
    private var lines: [[Line?]] = []
    private var pending: [(relay: Int, end: Int, frame: String)] = []
    /// Ends that are cut off: nothing reaches them or leaves them.
    var offline: Set<Int> = []
    /// Every wrap an end published, in order.
    var published: [(end: Int, wrap: NostrEvent)] = []
    /// A filter on what the relays are handed: return false to lose a wrap
    /// on its way (before any relay sees it).
    var carries: (Int, NostrEvent) -> Bool = { _, _ in true }
    /// The same filter on what an end transmits, before it is wrapped
    /// (where its type can still be seen): return false to lose it.
    var passes: (Int, Transmission) -> Bool = { _, _ in true }
    /// Without relays and without gift wraps: what one end transmits is
    /// handed to the other as the door would hand it over. For the checks
    /// that are about the state machines and their files only, and run
    /// hundreds of times.
    let direct: Bool
    private var directQueue: [(end: Int, opened: LinkIntake.Opened)] = []
    private var serial = 0

    init(_ name: String, relays count: Int = 1, phones phoneCount: Int = 1, start: Bool = true, direct: Bool = false) {
        self.direct = direct
        entropy = ScriptedEntropy(seed: "lab/" + name)
        relays = direct ? [] : (0..<count).map { FakeRelay(address: "ws://127.0.0.1:\(7_001 + $0)") }
        assistant = LabAssistant(label: "lab-assistant/" + name)
        lines.append(Array(repeating: nil, count: count))
        for index in 0..<phoneCount { addPhone(label: "lab-phone-\(index)/" + name) }
        if start {
            assistant.start(self)
            plugIn(0)
            settle()
        }
    }

    @discardableResult
    func addPhone(label: String) -> LabPhone {
        let phone = LabPhone(label: label)
        phones.append(phone)
        lines.append(Array(repeating: nil, count: relays.count))
        plugIn(phones.count)
        return phone
    }

    func endpoint(of phone: LabPhone) -> Int {
        (phones.firstIndex { $0 === phone } ?? 0) + 1
    }

    private func secret(of end: Int) -> LinkSecretKey { end == 0 ? assistant.secret : phones[end - 1].secret }

    /// (Re)connects an end to every relay: a new subscription for its own
    /// gift wraps.
    func plugIn(_ end: Int) {
        let key = secret(of: end).publicKey.hex
        for relay in relays.indices {
            if let old = lines[end][relay] { relays[relay].detach(old.client) }
            let attached = relays[relay].attach()
            var session = RelaySession(
                address: relays[relay].address, subscription: "bl",
                filter: RelayFilter(kinds: [GiftWrap.durableKind, GiftWrap.ephemeralKind], recipients: [key]))
            let outputs = session.connectionUp()
            lines[end][relay] = Line(client: attached.client, session: session)
            for frame in attached.frames { pending.append((relay, end, frame)) }
            handle(outputs, end: end, relay: relay)
        }
    }

    private func handle(_ outputs: [RelaySession.Output], end: Int, relay: Int, anyway: Bool = false) {
        for output in outputs {
            switch output {
            case .transmit(let frame):
                guard anyway || !offline.contains(end), let line = lines[end][relay] else { continue }
                for delivery in relays[relay].received(Array(frame.utf8), from: line.client, now: now) {
                    route(delivery, relay: relay)
                }
            case .event(let event):
                if end == 0 { assistant.incoming(event, self) } else { phones[end - 1].incoming(event, self) }
            default:
                break
            }
        }
    }

    func route(_ delivery: FakeRelay.Delivery, relay: Int) {
        for end in lines.indices where lines[end][relay]?.client == delivery.client {
            pending.append((relay, end, delivery.frame))
        }
    }

    /// Wraps and publishes to every relay.
    func publish(_ transmission: Transmission, author: LinkSecretKey, from end: Int, anyway: Bool = false) {
        guard anyway || passes(end, transmission) else { return }
        if direct {
            let target = LinkText.same(transmission.recipient.hex, assistant.secret.publicKey.hex)
                ? 0 : (phones.firstIndex { LinkText.same($0.key.hex, transmission.recipient.hex) } ?? -1) + 1
            guard anyway || !offline.contains(end), !offline.contains(target),
                  let envelope = try? LinkEnvelope(rumor: transmission.rumor, recipient: transmission.recipient) else { return }
            serial += 1
            let stored = transmission.delivery == .durable
            directQueue.append((target, LinkIntake.Opened(
                signer: author.publicKey, envelope: envelope, stored: stored,
                wrapID: LinkHex.encode(LinkDigest.sha256(Array("direct-\(serial)".utf8))),
                expiresAt: stored ? now.seconds + LinkLimits.durableLifetimeSeconds : nil)))
            return
        }
        guard let wrap = try? GiftWrap.wrap(
            transmission.rumor, author: author, recipient: transmission.recipient, delivery: transmission.delivery,
            now: now.seconds, entropy: &entropy) else { return }
        publish(wrap, from: end, anyway: anyway)
    }

    /// `anyway`: the wrap reaches the relays although its end is cut off
    /// (something signed with that end's key that comes from elsewhere).
    func publish(_ wrap: NostrEvent, from end: Int, anyway: Bool = false) {
        published.append((end, wrap))
        guard anyway || (!offline.contains(end) && carries(end, wrap)) else { return }
        for relay in relays.indices {
            guard var line = lines[end][relay] else { continue }
            let outputs = line.session.publish(wrap)
            lines[end][relay] = line
            handle(outputs, end: end, relay: relay, anyway: anyway)
        }
    }

    /// Carries frames until nothing moves any more. A process that died
    /// is started again, as a supervisor would.
    func settle() {
        var steps = 0
        while steps < 100_000 {
            revive()
            if !directQueue.isEmpty {
                steps += 1
                let next = directQueue.removeFirst()
                if next.end == 0 { assistant.incoming(opened: next.opened, self) } else { phones[next.end - 1].incoming(opened: next.opened, self) }
                continue
            }
            guard !pending.isEmpty else { return }
            steps += 1
            let next = pending.removeFirst()
            guard !offline.contains(next.end), var line = lines[next.end][next.relay] else { continue }
            let outputs = line.session.received(Array(next.frame.utf8), secret: secret(of: next.end), now: now, entropy: &entropy)
            lines[next.end][next.relay] = line
            handle(outputs, end: next.end, relay: next.relay)
        }
    }

    /// Restarts whatever died, and reconnects it.
    func revive() {
        if assistant.disk.dead {
            assistant.start(self)
            plugIn(0)
        }
        for (index, phone) in phones.enumerated() where phone.disk.dead {
            plugIn(index + 1)
            phone.start(self)
        }
    }

    // MARK: What the checks do

    func advance(_ seconds: Int64) {
        now = now.adding(seconds: seconds)
        assistant.run(assistant.machine.tick(now: now, entropy: &entropy), self)
        for phone in phones { phone.run(phone.machine.tick(now: now, entropy: &entropy), self) }
        settle()
    }

    /// Pairs a phone the way the product does: a secret on the computer,
    /// the code scanned by the phone.
    @discardableResult
    func pair(_ index: Int = 0, name: String = "iPhone") -> Bool {
        guard let secret = try? assistant.machine.startPairing(now: now, entropy: &entropy),
              let offer = try? PairingOffer(
                assistant: assistant.secret.publicKey, relays: direct ? ["ws://127.0.0.1:7001"] : relays.map { $0.address }, secret: secret, name: "Bree",
                expiresAt: now.seconds + PairingOffer.lifetimeSeconds),
              let payload = try? offer.payload(), let scanned = try? PairingOffer(payload: payload),
              let effects = try? phones[index].machine.pair(with: scanned, deviceName: name, app: "1.0", platform: "sim", now: now)
        else { return false }
        phones[index].run(effects, self)
        settle()
        return phones[index].machine.currentPhase == .paired && phones[index].machine.isReconciled
    }

    @discardableResult
    func say(_ text: String, from index: Int = 0) -> Bool {
        guard let effects = try? phones[index].machine.compose(.chat(text), now: now, entropy: &entropy) else { return false }
        phones[index].run(effects, self)
        settle()
        return true
    }

    @discardableResult
    func ask(_ message: ControlMessage?, from index: Int = 0) -> Bool {
        guard let message, let effects = try? phones[index].machine.request(message, now: now) else { return false }
        phones[index].run(effects, self)
        settle()
        return true
    }

    @discardableResult
    func post(_ text: String, to audience: LinkAudience = .everyDevice, role: LinkEnvelope.Role = .assistant) -> Bool {
        guard let effects = try? assistant.machine.post(.chat(text), role: role, to: audience, now: now, entropy: &entropy) else {
            return false
        }
        assistant.run(effects, self)
        settle()
        return true
    }

    /// Cuts an end off. A phone notices that its connections are gone.
    func cut(_ end: Int) {
        offline.insert(end)
        if end > 0 { phones[end - 1].machine.linkDown() }
    }

    func mend(_ end: Int) {
        offline.remove(end)
        plugIn(end)
        settle()
    }

    /// A phone opens a new session (the app came to the foreground).
    func session(_ index: Int = 0) {
        phones[index].run(phones[index].machine.beginSession(now: now, entropy: &entropy), self)
        settle()
    }

    /// Something a phone's key signs that its app would not transmit.
    func inject(_ envelope: LinkEnvelope, from index: Int = 0, stored: Bool = true) {
        let target = assistant.secret.publicKey
        guard let rumor = try? envelope.rumor(from: phones[index].key, to: target) else { return }
        publish(
            Transmission(recipient: target, rumor: rumor, delivery: stored ? .durable : .ephemeral), author: phones[index].secret,
            from: index + 1, anyway: true)
        settle()
    }

    func inject(_ message: ControlMessage?, from index: Int = 0, stored: Bool = true) {
        guard let message else { return }
        inject(LinkEnvelope(body: .control(message), sentAt: now), from: index, stored: stored)
    }

    /// The assistant process starts again (without a crash).
    func restartAssistant() {
        assistant.start(self)
        plugIn(0)
        settle()
    }

    /// Whether a transmission is a control message of this type (and,
    /// for a hello, one that answers a challenge or one that does not).
    static func isControl(_ transmission: Transmission, _ type: ControlType, echoing: Bool? = nil) -> Bool {
        guard transmission.rumor.kind == LinkEnvelope.controlKind, let message = try? ControlMessage(content: transmission.rumor.content),
              message.type == type else { return false }
        return echoing.map { message.has("echo") == $0 } ?? true
    }

    /// The control messages of a type among what an end transmitted.
    static func controls(_ transmissions: [Transmission], _ type: ControlType, echoing: Bool? = nil) -> [ControlMessage] {
        transmissions.filter { isControl($0, type, echoing: echoing) }.compactMap { try? ControlMessage(content: $0.rumor.content) }
    }

    static func command(_ id: String, _ line: String = "/prune") -> ControlMessage? {
        try? ControlMessage(.command, [.text("id", id), .text("line", line)])
    }

    static func keyAdd(_ id: String, key: String) -> ControlMessage? {
        try? ControlMessage(.keyAdd, [.text("id", id), .text("provider", "openrouter"), .text("key", key)])
    }
}
