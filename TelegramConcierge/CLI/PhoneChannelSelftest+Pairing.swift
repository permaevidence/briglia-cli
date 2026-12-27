import BrigliaLink
import Foundation
import NIOCore
import NIOPosix
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// Host groups of stage S6 (pairing): the production host over real files
// and loopback relays, simulated phones, a small store in the place of the
// inbound core. `host-qr`, `host-pairing`, `host-mirror`, `host-removal`,
// `host-reset`.

extension PhoneChannelSelftest {
    private static let outboxName = LinkFile.outbox.rawValue
    private static let pairingsName = LinkFile.pairings.rawValue
    private static let receiptsName = LinkFile.receipts.rawValue
    private static let hourTick: Int64 = 3_600_000

    /// A world with its relay and its host started, nothing paired.
    @MainActor
    private static func openWorld(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ code: String, tick: Int64 = 40) async -> ChannelWorld {
        let world = ChannelWorld(log, group, tick: tick)
        await world.startRelays()
        world.service.start()
        if world.addresses.isEmpty { log.check("\(code) the relay started", false) }
        return world
    }

    /// Long enough for a second try: after a recovery the assistant and a
    /// phone ask each other again only after 5 seconds.
    @MainActor
    private static func pumpUntil(_ world: ChannelWorld, _ done: @escaping @MainActor () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(30)
        while Date() < end {
            world.service.tickForTesting()
            await transportPause(0.05)
            if await done() { return true }
        }
        return false
    }

    /// A phone that is started and not paired.
    @MainActor
    private static func loosePhone(_ world: ChannelWorld) async -> TransportPhone {
        let phone = world.makePhone()
        world.phones.append(phone)
        await phone.simulator.start()
        return phone
    }

    private static func paired(_ phone: TransportPhone) async -> Bool {
        await transportEventually(6) { await phone.simulator.snapshot().reconciled }
    }

    private static func texts(_ phone: TransportPhone) -> [String] { phone.reports.shown.map(\.text) }

    private static func erased(_ phone: TransportPhone) -> Int {
        phone.reports.count { if case .erased = $0 { return true }; return false }
    }

    private static func unpairedReports(_ phone: TransportPhone) -> Int {
        phone.reports.count { if case .unpaired = $0 { return true }; return false }
    }

    // MARK: host-qr

    static func hostQR(_ log: TransportLog) {
        // (payload, version, SHA-256 of the rows joined by a line feed) as
        // the website's encoder made them (`node qrlib.mjs matrix M <text>`).
        let reference: [(String, Int, String)] = [
            ("briglia", 1, "84029ac858dbb70f5a505c376edfad24f8e28948b2aa6179cbce023b24856fbe"),
            ("briglia://pair?v=1&a=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8&r=0,1,2,3&s=AAECAwQFBgcICQoLDA0ODw&n=Bree&e=1800000600", 7,
             "b5754aeb0d132752c09b2e91f46e035724abc1e4c0bdec5d3e18657317416a5f"),
            ("briglia://pair?v=1&a=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8&r=ws%3A%2F%2F127.0.0.1%3A7001&s=AAECAwQFBgcICQoLDA0ODw&n=Bree%20di%20Matteo&e=1800000600", 9,
             "03629ed4892b9aa0509eee5fc43af2e4efa039f056cb4ed763e91861e9cfd480"),
            (String(repeating: "x", count: 213), 10, "f8a692e420006d88c10e55f6fb2f048c68ad07db0d7c3f134adf4ff3fc04aae2"),
            (String(repeating: "y", count: 84), 5, "ff067133357e328c489e88ede4795a0ae6c5c750047934f97af55b67d34fc4a7"),
            (String(repeating: "z", count: 85), 6, "d47ef849302399ac362ca65f31bd3d008f8598dec3b410b3e50320eabc8b2360"),
        ]
        var wrong: [String] = []
        for (payload, version, digest) in reference {
            guard let matrix = QRCode.encode(payload) else { wrong.append("nil for \(payload.prefix(12))"); continue }
            let mine = SHA256.hash(data: Data(matrix.rows.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
            if matrix.version != version || mine != digest || matrix.size != 17 + 4 * version {
                wrong.append("v\(matrix.version) for \(payload.prefix(12))")
            }
        }
        log.check("QR1 the code is, module for module, what the website's encoder makes for the same text (six texts, versions 1, 5, 6, 7, 9 and 10; byte mode, level M, the same mask)",
                  wrong.isEmpty, "\(wrong)")
        log.check("QR2 a text of 214 bytes does not fit version 10: no code, not a wrong one",
                  QRCode.encode(String(repeating: "x", count: 214)) == nil && QRCode.capacity(version: 10) == PairingOffer.maximumPayloadBytes)
        let small = QRCode.encode("briglia")
        let lines = small?.terminalLines() ?? []
        log.check("QR3 for the terminal: two rows of modules a line, a quiet zone of four modules on every side, every line as wide as the code",
                  lines.count == (21 + 8 + 1) / 2 && lines.allSatisfy { $0.count == 29 } && lines[0].allSatisfy { $0 == "\u{2588}" },
                  "\(lines.count) lines")
    }

    // MARK: host-pairing

    @MainActor
    static func hostPairing(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await pairingExpired(log, group)
        await pairingWrongAndReused(log, group)
        await pairingRace(log, group)
        await pairingFromZero(log, group)
        await pairingRelays(log, group)
    }

    @MainActor
    private static func pairingExpired(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = await openWorld(log, group, "PG1")
        let phone = await loosePhone(world)
        guard case .success(let code) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses) else {
            log.check("PG1 a code was made", false); await world.stop(); return
        }
        let open = world.service.snapshot().pairingOpen
        world.clock.advance(seconds: PairingOffer.lifetimeSeconds + 1)
        let refusedByPhone = (try? await phone.simulator.pair(payload: code)) == nil
        _ = await pumpUntil(world) { !world.service.snapshot().pairingOpen }
        // The same secret, in a code that says it is still good (what a
        // phone with a wrong clock would send): the assistant's clock decides.
        var late = false
        if let offer = try? PairingOffer(payload: code),
           let forged = try? PairingOffer(assistant: offer.assistant, relays: offer.relays, secret: offer.secret, name: offer.name,
                                          expiresAt: world.clock.now().seconds + 600).payload() {
            late = (try? await phone.simulator.pair(payload: forged)) != nil
        }
        await transportPause(0.6)
        let after = world.service.snapshot()
        log.check("PG1 a code is good for ten minutes: after them the phone's app refuses it, and a request with the same secret that reaches the assistant pairs nothing",
                  open && refusedByPhone && late && after.devices.isEmpty && !after.pairingOpen && world.store.pairedNotes == 0,
                  "open \(open) refusedByPhone \(refusedByPhone) late \(late) devices \(after.devices.count)")
        // The page was closed: the code stops working at once.
        guard case .success(let second) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses) else {
            log.check("PG2 a second code was made", false); await world.stop(); return
        }
        world.service.cancelPairingOffer()
        _ = try? await phone.simulator.pair(payload: second)
        await transportPause(0.6)
        log.check("PG2 a code that was cancelled (a surface's own Cancel; closing the page cancels nothing) pairs nothing",
                  !world.service.snapshot().pairingOpen && world.service.snapshot().devices.isEmpty)
        await world.stop()
    }

    @MainActor
    private static func pairingWrongAndReused(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = await openWorld(log, group, "PG3")
        guard case .success(let code) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses),
              let offer = try? PairingOffer(payload: code) else {
            log.check("PG3 a code was made", false); await world.stop(); return
        }
        // Five phones try a wrong secret: the attempt limit.
        var wrongSecret = offer.secret
        wrongSecret[0] ^= 0xff
        let wrong = (try? PairingOffer(assistant: offer.assistant, relays: offer.relays, secret: wrongSecret, name: offer.name, expiresAt: offer.expiresAt).payload()) ?? ""
        for _ in 0..<PendingPairing.maximumAttempts {
            let guesser = await loosePhone(world)
            _ = try? await guesser.simulator.pair(payload: wrong)
        }
        let spent = await transportEventually(8) { (world.service.snapshot().counted["pairWrong"] ?? 0) >= PendingPairing.maximumAttempts }
        let honest = await loosePhone(world)
        _ = try? await honest.simulator.pair(payload: code)
        await transportPause(0.8)
        let after = world.service.snapshot()
        log.check("PG3 five wrong secrets end the code: the right secret no longer pairs after them, and nobody was paired",
                  spent && after.devices.isEmpty && !after.pairingOpen && world.store.pairedNotes == 0,
                  "wrong \(after.counted["pairWrong"] ?? 0) devices \(after.devices.count) open \(after.pairingOpen)")
        // A code pairs one phone; the same code again pairs nobody.
        guard case .success(let good) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses) else {
            log.check("PG4 a code was made", false); await world.stop(); return
        }
        let first = await loosePhone(world)
        _ = try? await first.simulator.pair(payload: good)
        let firstPaired = await paired(first)
        let second = await loosePhone(world)
        _ = try? await second.simulator.pair(payload: good)
        await transportPause(0.8)
        let secondState = await second.simulator.snapshot()
        log.check("PG4 a code is used once: the first phone is paired, the same code scanned by a second phone pairs nobody",
                  firstPaired && world.service.snapshot().devices.count == 1 && !secondState.reconciled && world.store.pairedNotes == 1,
                  "first \(firstPaired) devices \(world.service.snapshot().devices.count) second \(secondState.phase)")
        // A new code ends the former one.
        guard case .success(let older) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses),
              case .success(let newer) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses) else {
            log.check("PG5 two codes were made", false); await world.stop(); return
        }
        let third = await loosePhone(world)
        _ = try? await third.simulator.pair(payload: older)
        await transportPause(0.6)
        let olderPairs = world.service.snapshot().devices.count == 2
        let fourth = await loosePhone(world)
        _ = try? await fourth.simulator.pair(payload: newer)
        let newerPairs = await paired(fourth)
        log.check("PG5 a new code ends the former one: the older code pairs nobody, the newer one pairs",
                  !olderPairs && newerPairs && world.service.snapshot().devices.count == 2,
                  "older \(olderPairs) newer \(newerPairs) devices \(world.service.snapshot().devices.count)")
        await world.stop()
    }

    @MainActor
    private static func pairingRace(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = await openWorld(log, group, "PG6")
        guard case .success(let code) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses) else {
            log.check("PG6 a code was made", false); await world.stop(); return
        }
        let one = await loosePhone(world)
        let two = await loosePhone(world)
        async let a: Void? = try? one.simulator.pair(payload: code)
        async let b: Void? = try? two.simulator.pair(payload: code)
        _ = await (a, b)
        _ = await transportEventually(6) { world.service.snapshot().devices.count >= 1 }
        await transportPause(0.8)
        let oneState = await one.simulator.snapshot(), twoState = await two.simulator.snapshot()
        let winners = [oneState.reconciled, twoState.reconciled].filter { $0 }.count
        log.check("PG6 two phones scan one code at the same moment: exactly one is paired, and the assistant was told of one pairing",
                  winners == 1 && world.service.snapshot().devices.count == 1 && world.store.pairedNotes == 1 && !world.service.snapshot().pairingOpen,
                  "winners \(winners) devices \(world.service.snapshot().devices.count) notes \(world.store.pairedNotes)")
        await world.stop()
    }

    @MainActor
    private static func pairingFromZero(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired() else { log.check("PG7 the world started", false); await world.stop(); return }
        _ = world.service.post("PG7 before the second phone")
        _ = await transportEventually(6) { world.shown(0) == ["PG7 before the second phone"] }
        let pairedSecond = await world.pairPhone()
        _ = world.service.post("PG7 after the second phone")
        let both = await transportEventually(6) { world.shown(0).count == 2 && world.shown(1) == ["PG7 after the second phone"] }
        await transportPause(0.4)
        let second = world.phones[1].reports.shown
        log.check("PG7 a second phone starts from zero: it gets nothing that was written before its pairing, and its own stream starts at number 1",
                  pairedSecond && both && world.shown(1) == ["PG7 after the second phone"] && second.first?.number == 1
                    && world.shown(0) == ["PG7 before the second phone", "PG7 after the second phone"],
                  "\(world.shown(0)) \(world.shown(1)) number \(second.first?.number ?? -1)")
        await world.stop()
    }

    @MainActor
    private static func pairingRelays(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired() else { log.check("PG8 the world started", false); await world.stop(); return }
        // With a phone paired a new code names the saved addresses, whatever the default is.
        let other = ["ws://127.0.0.1:9"]
        var names = false
        if case .success(let code) = world.service.pairingOffer(name: "Bree", defaultRelays: other), let offer = try? PairingOffer(payload: code) {
            names = offer.relays == world.addresses.compactMap { try? RelayEndpoint(loopback: $0).text }
        }
        let direct = world.service.pairingOffer(relays: other, name: "Bree")
        log.check("PG8 with a phone paired a new code names the relay addresses that phone was told, not the default ones (other addresses are refused, as before)",
                  names && direct == .failure(.relays), "names \(names) direct \(direct)")
        await world.stop()
    }

    // MARK: host-mirror

    @MainActor
    static func hostMirror(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await mirrorPlain(log, group)
        await mirrorScope(log, group)
        await mirrorKept(log, group)
    }

    @MainActor
    private static func twoPhoneWorld(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ code: String, tick: Int64 = 40) async -> ChannelWorld? {
        let world = ChannelWorld(log, group, tick: tick)
        guard await world.startPaired(), await world.pairPhone() else {
            log.check("\(code) two phones paired", false)
            await world.stop()
            return nil
        }
        return world
    }

    @MainActor
    private static func mirrorPlain(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await twoPhoneWorld(log, group, "MR1") else { return }
        _ = try? await world.phones[0].simulator.say("MR1 typed on the first phone")
        let copied = await transportEventually(6) { world.shown(1) == ["MR1 typed on the first phone"] }
        await transportPause(0.4)
        let entry = world.phones[1].reports.shown.first
        log.check("MR1 a text typed on one phone is copied to the other, once, as the user's own text; the phone that typed it gets no copy, and the assistant took it once",
                  copied && entry?.role == "user" && world.shown(0).isEmpty && world.store.order == ["MR1 typed on the first phone"]
                    && world.service.snapshot().mirrored == 1,
                  "\(world.shown(0)) \(world.shown(1)) role \(entry?.role ?? "-") mirrored \(world.service.snapshot().mirrored)")
        // Not saved, then saved on the resend: one copy, made at the acceptance.
        world.store.next = [.notSaved]
        _ = try? await world.phones[0].simulator.say("MR2 not saved at first")
        _ = await transportEventually(4) { (world.store.saveCalls["MR2 not saved at first"] ?? 0) >= 1 }
        let none = world.shown(1).count == 1
        world.resendDue()
        let later = await transportEventually(8) { world.shown(1).last == "MR2 not saved at first" }
        world.resendDue(20)
        await transportPause(0.6)
        log.check("MR2 a text the assistant did not take is not copied; when its resend is taken it is copied once, and a later resend of the stored text makes no second copy",
                  none && later && world.shown(1) == ["MR1 typed on the first phone", "MR2 not saved at first"] && world.service.snapshot().mirrored == 2,
                  "none \(none) later \(later) \(world.shown(1)) mirrored \(world.service.snapshot().mirrored)")
        // An uncertain save, and a sign-in address: never copied.
        world.store.next = [.uncertain]
        _ = try? await world.phones[0].simulator.say("MR3 uncertain")
        _ = try? await world.phones[0].simulator.say("signin:MR3-address")
        _ = await transportEventually(4) { world.store.signInRuns["signin:MR3-address"] == 1 }
        await transportPause(0.5)
        log.check("MR3 a text whose save is uncertain and a sign-in address typed on a phone are not copied to the other phone",
                  world.shown(1).count == 2 && world.service.snapshot().mirrored == 2, "\(world.shown(1))")
        await world.stop()
        // One phone only: nothing is written for nobody.
        let single = ChannelWorld(log, group)
        guard await single.startPaired() else { log.check("MR4 the world started", false); await single.stop(); return }
        _ = try? await single.phones[0].simulator.say("MR4 the only phone")
        _ = await transportEventually(4) { single.store.order == ["MR4 the only phone"] }
        await transportPause(0.3)
        log.check("MR4 with one phone paired nothing is copied: no entry is written to the outgoing log for a typed text",
                  single.service.snapshot().mirrored == 0 && !single.outboxHolds("MR4 the only phone") && single.shown(0).isEmpty)
        await single.stop()
    }

    /// Who the copy is for is decided when the text is handed to the
    /// assistant, not when the assistant returns.
    @MainActor
    private static func mirrorScope(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await twoPhoneWorld(log, group, "MR5") else { return }
        world.store.held = true
        _ = try? await world.phones[0].simulator.say("MR5 typed before the third phone was paired")
        _ = await transportEventually(4) { (world.store.saveCalls["MR5 typed before the third phone was paired"] ?? 0) == 1 }
        let third = await world.pairPhone()
        world.store.release()
        let copied = await transportEventually(6) { world.shown(1) == ["MR5 typed before the third phone was paired"] }
        await transportPause(0.5)
        log.check("MR5 a phone that was paired while the text was inside the assistant gets no copy of it (nothing from before its pairing); the phone that was paired gets it",
                  third && copied && world.shown(2).isEmpty && world.service.snapshot().mirrored == 1, "\(world.shown(1)) \(world.shown(2))")
        // The other phone is removed while the text is inside: no copy.
        guard let second = await world.device(1) else { log.check("MR6 the second phone's key", false); await world.stop(); return }
        world.store.held = true
        _ = try? await world.phones[0].simulator.say("MR6 typed before the second phone was removed")
        _ = await transportEventually(4) { (world.store.saveCalls["MR6 typed before the second phone was removed"] ?? 0) == 1 }
        let removed = world.service.unpair(second) == .taken
        let before = world.service.snapshot().outdatedSends
        world.store.release()
        _ = await transportEventually(4) { world.store.order.contains("MR6 typed before the second phone was removed") }
        await transportPause(0.5)
        let third6 = await transportEventually(6) { world.shown(2) == ["MR6 typed before the second phone was removed"] }
        log.check("MR6 a phone that was removed while the text was inside the assistant gets no copy (dropped and counted); the third phone, paired when this text was handed over, gets it",
                  removed && world.shown(1).count == 1 && third6 && world.service.snapshot().outdatedSends == before + 1,
                  "\(world.shown(1)) \(world.shown(2)) outdated \(world.service.snapshot().outdatedSends - before)")
        await world.stop()
    }

    /// The copy is kept like every text of the channel when the outgoing
    /// log cannot be written, and goes behind what is already kept.
    @MainActor
    private static func mirrorKept(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await twoPhoneWorld(log, group, "MR7", tick: hourTick) else { return }
        world.disk.failNextSaveForTesting(of: outboxName, .before)
        try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: "MR7 a reply that is kept")
        let kept = world.service.snapshot().heldSends
        _ = try? await world.phones[0].simulator.say("MR7 typed while a reply is kept")
        // A recovery while the text is inside the assistant ends the copy.
        _ = await transportEventually { world.service.snapshot().mirrored == 1 }
        let done = await pumpUntil(world) { world.shown(1).count == 2 && world.shown(0).count == 1 }
        log.check("MR7 while a reply is kept (the outgoing log could not be written) the copy of a typed text goes behind it: the other phone shows the reply first, then the copy",
                  kept >= 1 && done && world.shown(1) == ["MR7 a reply that is kept", "MR7 typed while a reply is kept"]
                    && world.shown(0) == ["MR7 a reply that is kept"],
                  "kept \(kept) copied \(world.service.snapshot().mirrored) \(world.shown(0)) \(world.shown(1))")
        await world.stop()
    }

    // MARK: host-removal

    @MainActor
    static func hostRemoval(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await removalForms(log, group)
        await removalEraseLost(log, group)
        await removalSamePhoneAgain(log, group)
    }

    @MainActor
    private static func removalForms(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await twoPhoneWorld(log, group, "RX1") else { return }
        _ = world.service.post("RX1 for both phones")
        _ = await transportEventually(6) { world.shown(0).count == 1 && world.shown(1).count == 1 }
        guard let first = await world.device(0), let second = await world.device(1) else {
            log.check("RX1 the phones' keys", false); await world.stop(); return
        }
        let plain = world.service.unpair(first) == .taken
        let told = await transportEventually(6) { unpairedReports(world.phones[0]) == 1 }
        await transportPause(0.4)
        log.check("RX1 Remove: the phone is told and is no longer paired; it is not asked to erase anything; the other phone is untouched",
                  plain && told && erased(world.phones[0]) == 0 && world.service.snapshot().devices.count == 1 && world.service.snapshot().erasuresOwed == 0
                    && unpairedReports(world.phones[1]) == 0,
                  "told \(told) erased \(erased(world.phones[0])) owed \(world.service.snapshot().erasuresOwed)")
        let withErase = world.service.unpair(second, erase: true) == .taken
        let wiped = await transportEventually(6) { erased(world.phones[1]) == 1 && unpairedReports(world.phones[1]) == 1 }
        log.check("RX2 Remove and erase: the phone is told, is no longer paired and erases its chat of this assistant; the assistant keeps the duty on record",
                  withErase && wiped && world.service.snapshot().devices.isEmpty && world.service.snapshot().erasuresOwed == 1
                    && world.service.reach == .none,
                  "wiped \(wiped) owed \(world.service.snapshot().erasuresOwed)")
        await world.restart()
        _ = await pumpUntil(world) { world.service.snapshot().pause == nil }
        log.check("RX3 the duty is in the pairings file: it is there after the assistant starts again", world.service.snapshot().erasuresOwed == 1)
        await world.stop()
    }

    /// The phone was away when it was removed, and the relay has lost the
    /// farewell by the time it is back.
    @MainActor
    private static func removalEraseLost(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired(), let device = await world.device(0) else {
            log.check("RX4 the world started", false); await world.stop(); return
        }
        _ = world.service.post("RX4 on the lost phone")
        _ = await transportEventually(6) { world.shown(0).count == 1 }
        let lost = world.phones[0]
        // The relays are away when the phone is removed, and the assistant
        // starts again before they are back: the farewell never left.
        await world.relaysDown()
        let removed = world.service.unpair(device, erase: true) == .taken
        await world.restart()
        let before = await lost.simulator.snapshot()
        let unaware = before.phase == .paired && erased(lost) == 0 && unpairedReports(lost) == 0
        await world.relaysUp()
        // Nobody is paired, and the assistant still listens, because an
        // erase is owed.
        let listening = await transportEventually(8) { world.service.snapshot().hasSet && world.service.snapshot().relaysUp > 0 }
        _ = await transportEventually(8) { await lost.simulator.snapshot().relaysUp > 0 }
        await lost.simulator.openSession()
        let wiped = await transportEventually(10) { erased(lost) == 1 && unpairedReports(lost) == 1 }
        let state = await lost.simulator.snapshot()
        log.check("RX4 the farewell of Remove and erase never left (the relays were away and the assistant started again) and no phone is paired: the assistant still listens (an erase is owed), and when the lost phone says hello it is told, is unpaired and erases its chat",
                  removed && unaware && listening && wiped && state.phase == .unpaired && (world.service.snapshot().counted["removedHeard"] ?? 0) >= 1
                    && world.service.snapshot().devices.isEmpty,
                  "removed \(removed) unaware \(unaware) listening \(listening) wiped \(wiped) phase \(state.phase) heard \(world.service.snapshot().counted["removedHeard"] ?? 0)")
        // A plain removal owes no erase; the removed phone is told when it
        // is heard all the same (PH5), so the assistant listens after a
        // restart with nobody paired.
        let plain = ChannelWorld(log, group)
        guard await plain.startPaired(), let other = await plain.device(0) else { log.check("RX4b the world started", false); await plain.stop(); await world.stop(); return }
        _ = plain.service.unpair(other)
        await transportPause(0.3)
        await plain.restart()
        await transportPause(0.5)
        log.check("RX4b after a plain removal of the last phone and a restart no erase is owed, and the relays are dialled for the removed phone alone",
                  plain.service.snapshot().hasSet && plain.service.snapshot().setsMade == 1 && plain.service.snapshot().erasuresOwed == 0
                    && plain.service.snapshot().devices.isEmpty)
        await plain.stop()
        await world.stop()
    }

    /// The same phone is paired again with the same assistant.
    @MainActor
    private static func removalSamePhoneAgain(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group, tick: hourTick)
        guard await world.startPaired(), let device = await world.device(0) else {
            log.check("RX5 the world started", false); await world.stop(); return
        }
        let assistantBefore = await world.phones[0].simulator.snapshot().assistant
        // A text is kept for the phone as it is paired now.
        world.disk.failNextSaveForTesting(of: outboxName, .before)
        try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: "RX5 kept for the first pairing")
        let kept = world.service.snapshot().heldSends == 1
        let removed = world.service.unpair(device) == .taken
        _ = await transportEventually(6) { unpairedReports(world.phones[0]) == 1 }
        guard case .success(let code) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses),
              (try? await world.phones[0].simulator.pair(payload: code)) != nil else {
            log.check("RX5 the same phone scanned a new code", false); await world.stop(); return
        }
        let again = await paired(world.phones[0])
        let before = world.shown(0).count
        _ = await pumpUntil(world) { world.service.snapshot().heldSends == 0 }
        _ = world.service.post("RX5 after the second pairing")
        let fresh = await transportEventually(6) { world.shown(0).last == "RX5 after the second pairing" }
        await transportPause(0.4)
        let state = await world.phones[0].simulator.snapshot()
        let offer = try? PairingOffer(payload: code)
        log.check("RX5 the same phone paired again with the same assistant: the code names the same assistant key as before (the phone can tell it is the same assistant), and the phone has a new key of its own",
                  removed && again && offer?.assistant.hex == assistantBefore && state.assistant == assistantBefore && state.device != device.hex,
                  "again \(again) same \(offer?.assistant.hex == assistantBefore)")
        log.check("RX6 a text that was kept for the removed pairing is not written into the later pairing of the same phone: it is dropped and counted, and the new stream starts with what was written after it",
                  kept && fresh && world.shown(0).count == before + 1 && !world.shown(0).contains("RX5 kept for the first pairing")
                    && world.service.snapshot().outdatedSends == 1 && world.phones[0].reports.shown.last?.number == 1,
                  "kept \(kept) \(world.shown(0)) outdated \(world.service.snapshot().outdatedSends)")
        await world.stop()
    }

    // MARK: host-reset

    @MainActor
    static func hostReset(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await resetPlain(log, group)
        await resetBusyAndStopped(log, group)
        await resetFailures(log, group)
    }

    private static let linkFiles = [LinkFile.pairings.rawValue, LinkFile.receipts.rawValue, LinkFile.outbox.rawValue, PhoneLinkDisk.relaysFileName]

    @MainActor
    private static func resetPlain(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await twoPhoneWorld(log, group, "RZ1", tick: hourTick) else { return }
        _ = world.service.post("RZ1 before the reset")
        _ = await transportEventually(6) { world.shown(0).count == 1 && world.shown(1).count == 1 }
        let oldKey = world.keys.current?.publicKey.hex
        // A text is kept when the reset comes: it must not survive it.
        world.disk.failNextSaveForTesting(of: outboxName, .before)
        try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: "RZ1 kept when the reset came")
        let changes = world.store.audienceChanges
        let outcome = world.service.reset()
        let after = world.service.snapshot()
        let left = world.filesInDirectory().filter { linkFiles.contains($0) }
        log.check("RZ1 reset phone link: every file of the link and the assistant's key are gone, no phone is paired, no text can reach a phone, and the assistant was told that the phones changed",
                  outcome == .taken && left.isEmpty && world.keys.current == nil && world.keys.removals == 1 && after.pause == .noKey && after.devices.isEmpty
                    && world.service.reach == .none && !world.service.hasReceipts && world.store.audienceChanges == changes + 1 && after.heldSends == 0
                    && after.resets == 1,
                  "outcome \(outcome) left \(left) pause \(after.pause as Any) held \(after.heldSends)")
        // A phone of before types: nothing of it is taken.
        _ = try? await world.phones[0].simulator.say("RZ2 from a phone of before the reset")
        world.resendDue()
        await transportPause(0.8)
        // A new pairing: another assistant key, a stream from 1, nothing of before.
        let third = await loosePhone(world)
        var newKey: String?
        if case .success(let code) = world.service.pairingOffer(name: "Bree", defaultRelays: world.addresses) {
            newKey = (try? PairingOffer(payload: code))?.assistant.hex
            _ = try? await third.simulator.pair(payload: code)
        }
        let pairedAgain = await paired(third)
        _ = await pumpUntil(world) { world.service.snapshot().heldSends == 0 }
        _ = world.service.post("RZ2 after the reset")
        let got = await transportEventually(6) { texts(third) == ["RZ2 after the reset"] }
        await transportPause(0.4)
        log.check("RZ2 after a reset the next code names another assistant key; a phone of before is not heard (its text is taken by nobody) and gets nothing; the new phone starts at number 1 and gets nothing of before, the kept text included",
                  pairedAgain && newKey != nil && newKey != oldKey && got && third.reports.shown.first?.number == 1
                    && world.store.order.isEmpty && world.shown(0).count == 1 && world.shown(1).count == 1,
                  "paired \(pairedAgain) newKey \(newKey != oldKey) \(texts(third)) store \(world.store.order) \(world.shown(0))")
        await world.stop()
    }

    @MainActor
    private static func resetBusyAndStopped(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired() else { log.check("RZ3 the world started", false); await world.stop(); return }
        world.store.held = true
        _ = try? await world.phones[0].simulator.say("RZ3 inside the assistant")
        _ = await transportEventually(4) { (world.store.saveCalls["RZ3 inside the assistant"] ?? 0) == 1 }
        let busy = world.service.reset()
        let untouched = world.filesInDirectory().contains(pairingsName) && world.keys.current != nil && world.service.snapshot().devices.count == 1
        world.store.release()
        _ = await transportEventually(4) { world.store.order == ["RZ3 inside the assistant"] }
        log.check("RZ3 a reset while a phone's text is inside the assistant is refused (`busy`) and removes nothing",
                  busy == .refused(.busy) && untouched, "\(busy) untouched \(untouched)")
        await world.service.stop()
        log.check("RZ4 a reset of a host that was stopped is refused and removes nothing",
                  world.service.reset() == .refused(.stopped) && world.filesInDirectory().contains(pairingsName) && world.keys.current != nil)
        await world.stop()
    }

    /// A reset that fails in the middle, at each of its steps.
    @MainActor
    private static func resetFailures(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        // The first removal fails: nothing is gone.
        let first = ChannelWorld(log, group, tick: hourTick)
        guard await first.startPaired() else { log.check("RZ5 the world started", false); await first.stop(); return }
        first.disk.failNextSaveForTesting(of: pairingsName, .before)
        let refused = first.service.reset()
        _ = await pumpUntil(first) { first.service.snapshot().pause == nil }
        log.check("RZ5 a reset whose first removal fails is reported as not finished; the pairing is still there after the files were read again, and a second reset finishes",
                  refused == .unknown && first.service.snapshot().devices.count == 1 && first.keys.current != nil && first.service.reset() == .taken
                    && first.keys.current == nil,
                  "\(refused) devices \(first.service.snapshot().devices.count)")
        await first.stop()
        // The pairings file is gone and a later step fails: no phone of before is paired, whatever is left.
        for (step, label) in [(receiptsName, "the receipts"), (outboxName, "the outgoing log"), ("key", "the key")] {
            let world = ChannelWorld(log, group, tick: hourTick)
            guard await world.startPaired() else { log.check("RZ6 the world started", false); await world.stop(); continue }
            if step == "key" { world.keys.setFailing(true) } else { world.disk.failNextSaveForTesting(of: step, .before) }
            let partial = world.service.reset()
            world.keys.setFailing(false)
            await world.restart()
            _ = await pumpUntil(world) { world.service.snapshot().pause == nil || world.service.snapshot().pause == .noKey }
            _ = try? await world.phones[0].simulator.say("RZ6 from the phone of before")
            world.resendDue()
            await transportPause(0.6)
            let middle = world.service.snapshot()
            let finished = world.service.reset()
            log.check("RZ6 a reset that fails at \(label) is reported as not finished; after a restart no phone of before is paired and its text is taken by nobody; a second reset finishes",
                      partial == .unknown && middle.devices.isEmpty && world.store.order.isEmpty && finished == .taken && world.keys.current == nil
                        && world.filesInDirectory().filter { linkFiles.contains($0) }.isEmpty,
                      "\(partial) devices \(middle.devices.count) store \(world.store.order) finished \(finished) left \(world.filesInDirectory())")
            await world.stop()
        }
        // Files that cannot be read do not hold a reset back.
        let damaged = ChannelWorld(log, group, tick: hourTick)
        guard await damaged.startPaired() else { log.check("RZ7 the world started", false); await damaged.stop(); return }
        damaged.disk.setUnreadableForTesting(pairingsName, true)
        await damaged.restart()
        let dark = damaged.service.snapshot().pause
        let outcome = damaged.service.reset()
        damaged.disk.setUnreadableForTesting(pairingsName, false)
        log.check("RZ7 a link whose files cannot be read is reset all the same (that is what a reset is for)",
                  dark != nil && outcome == .taken && damaged.keys.current == nil && !damaged.filesInDirectory().contains(pairingsName),
                  "dark \(dark as Any) \(outcome)")
        await damaged.stop()
    }
}
