import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Groups `link-uncertain`, `link-outcomes`, `link-siblings` and
// `link-assistant` (stage S4, corrections after the second review, findings
// R6 and R7 and their family): a host whose file cannot be read does not
// know whether its pairing stands. It then has no relay connections at all:
// nothing that waited is published, nothing is dialled, read, opened,
// deleted, stored or erased, and an operation whose save could not be read
// back is neither refused nor taken but said to be not known yet, and
// determined when the file can be read.
//
// Every scenario runs twice: with the save that replaced the file before it
// reported the failure (`.after`: what was asked did happen) and with the
// one that left the file as it was (`.before`). While the file cannot be
// read the two look the same from outside, and must.

extension PhoneTransportSelftest {
    static func count(_ phone: TransportPhone, _ matches: @escaping (PhoneSimulator.Report) -> Bool) -> Int {
        phone.reports.count(matches)
    }

    static func unpairedCount(_ phone: TransportPhone) -> Int {
        count(phone) { if case .unpaired = $0 { return true }; return false }
    }

    static func pairedCount(_ phone: TransportPhone) -> Int {
        count(phone) { if case .paired = $0 { return true }; return false }
    }

    /// What the host reported about operations that had been not known.
    static func determinations(_ phone: TransportPhone) -> [String] {
        phone.reports.reports.compactMap { report in
            guard case .determined(let operation, let taken) = report else { return nil }
            switch operation {
            case .text(let text): return "text \(text) \(taken)"
            case .request(let id): return "request \(id) \(taken)"
            case .forget: return "forget \(taken)"
            }
        }
    }

    /// The stored gift wraps the relays hold for a key (they were told to
    /// keep what they are asked to delete), opened with that key: what
    /// was ever published for it.
    static func published(_ world: TransportWorld, for secret: LinkSecretKey) async -> [String] {
        let hex = secret.publicKey.hex
        var contents: [String] = []
        for server in world.servers {
            let stored = await server.withRelay { relay in
                relay.storedEvents.filter { event in event.kind == GiftWrap.durableKind && event.tags.contains { $0.count > 1 && $0[0] == "p" && $0[1] == hex } }
            } ?? []
            for wrap in stored {
                if let opened = try? GiftWrap.unwrap(wrap, recipient: secret, now: world.clock.now().seconds, acceptSigner: { _ in true }) {
                    contents.append(opened.rumor.content)
                }
            }
        }
        return contents
    }

    /// The ids of the stored gift wraps the relays hold for a key now.
    static func storedIDs(_ world: TransportWorld, for hex: String) async -> Set<String> {
        var ids = Set<String>()
        for server in world.servers {
            let stored = await server.withRelay { relay in
                relay.storedEvents.filter { event in event.kind == GiftWrap.durableKind && event.tags.contains { $0.count > 1 && $0[0] == "p" && $0[1] == hex } }.map { $0.id }
            } ?? []
            ids.formUnion(stored)
        }
        return ids
    }

    static func openConnections(_ world: TransportWorld) async -> Int {
        var open = 0
        for server in world.servers { open += await server.currentStats().open }
        return open
    }

    /// A world whose relays keep what they are asked to delete, with a
    /// paired phone that has one entry in its chat.
    static func uncertainWorld(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ code: String, keep: Bool = true) async -> TransportWorld? {
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 2)
        if keep {
            for server in world.servers { _ = await server.withRelay { $0.faults.keepDeleted = true } }
        }
        guard await world.pairPhone() else {
            log.check("\(code) pairing", false)
            await world.stop()
            return nil
        }
        let phone = world.phones[0]
        await world.assistant.post("old chat")
        let first = await transportEventually { await said(phone) == ["old chat"] }
        guard first else {
            log.check("\(code) a first entry", false)
            await world.stop()
            return nil
        }
        return world
    }

    static func name(_ fault: TransportDisk.Fault) -> String {
        fault == .after ? "replaced the file and reported a failure" : "failed before it changed the file"
    }

    // MARK: R6, a "forget" whose outcome is not known

    static func linkUncertainForget(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        for (fault, code) in [(TransportDisk.Fault.after, "PK40"), (TransportDisk.Fault.before, "PK41")] {
            guard let world = await uncertainWorld(log, group, code) else { continue }
            let phone = world.phones[0]
            let assistant = await phone.simulator.snapshot().assistant
            await world.relaysDown()
            _ = await transportEventually { await phone.simulator.snapshot().relaysUp == 0 }
            let text = "typed before a forget whose outcome was not known (\(code))"
            _ = try? await phone.simulator.say(text)
            let waiting = await phone.simulator.relayStatus()?.waiting ?? 0
            let sessions = await phone.simulator.snapshot().sessions
            let unpairedBefore = unpairedCount(phone)
            let pairedBefore = pairedCount(phone)
            let erasesBefore = phone.store.erases

            phone.store.disk.fail(.app, fault)
            phone.store.disk.makeUnreadable(.app, true)
            let outcome = await phone.simulator.forget()
            let first = await phone.simulator.snapshot()
            let noSet = await phone.simulator.relayStatus() == nil

            // The relays come back while the file still cannot be read,
            // and the app comes to the foreground.
            await world.relaysUp()
            _ = await transportEventually { await world.assistant.snapshot().relaysUp == 2 }
            await phone.simulator.openSession()
            await transportPause(1.0)
            let open = await openConnections(world)
            let left = await published(world, for: world.stores.secret)
            let during = await phone.simulator.snapshot()
            let stillNoSet = await phone.simulator.relayStatus() == nil
            let unknown = outcome == .undetermined && first.indeterminate && first.phase == .paused && first.undetermined == .forget
                && waiting >= 1
            let quiet = noSet && stillNoSet && open == 2 && !left.contains { $0.contains(text) } && !world.stores.texts.contains(text)
                && during.sessions == sessions && during.indeterminate && phone.store.erases == erasesBefore
                && unpairedCount(phone) == unpairedBefore && phone.store.texts(assistant) == ["old chat"]
            log.check("\(code)a a \"forget\" whose save \(name(fault)), with the file unreadable afterwards, is said to be not known: neither ended nor as it was",
                      unknown, "outcome \(outcome) waiting \(waiting) \(first)")
            log.check("\(code)b while the file cannot be read the phone has no relay connections: the relays' return and the app's return dial nothing, publish nothing of what waited, open no session, erase nothing",
                      quiet, "no set \(noSet)/\(stillNoSet) open \(open) published \(left.filter { $0.contains(text) }.count) sessions \(during.sessions - sessions) erases \(phone.store.erases - erasesBefore) \(during)")

            phone.store.disk.makeUnreadable(.app, false)
            if fault == .after {
                let cleaned = await transportEventually(8) {
                    let snapshot = await phone.simulator.snapshot()
                    return snapshot.phase == .unpaired && !snapshot.indeterminate && !snapshot.mustErase && phone.store.texts(assistant).isEmpty
                }
                await transportPause(0.8)
                let later = await published(world, for: world.stores.secret)
                let closed = await phone.simulator.relayStatus() == nil
                let stillOpen = await openConnections(world)
                log.check("\(code)c when the file can be read it says the pairing ended: the app is told once what became of the forget, the chat is erased, and the text typed before it never leaves",
                          cleaned && closed && stillOpen == 2 && determinations(phone) == ["forget true"] && unpairedCount(phone) == unpairedBefore + 1
                            && !later.contains { $0.contains(text) } && !world.stores.texts.contains(text) && phone.store.erases == erasesBefore + 1,
                          "cleaned \(cleaned) closed \(closed) open \(stillOpen) \(determinations(phone)) unpaired \(unpairedCount(phone) - unpairedBefore) erases \(phone.store.erases - erasesBefore)")
            } else {
                let back = await transportEventually {
                    let snapshot = await phone.simulator.snapshot()
                    return snapshot.phase == .paired && snapshot.reconciled && world.stores.texts.last == text && snapshot.unanswered == 0
                }
                await transportPause(0.4)
                log.check("\(code)c when the file can be read it says the pairing stands: the app is told once that nothing was forgotten, nothing was erased, and the text that waited is delivered once over new connections",
                          back && determinations(phone) == ["forget false"] && unpairedCount(phone) == unpairedBefore && pairedCount(phone) == pairedBefore
                            && phone.store.texts(assistant) == ["old chat"] && phone.store.erases == erasesBefore
                            && world.stores.texts.filter { $0 == text }.count == 1,
                          "back \(back) \(determinations(phone)) \(world.stores.texts.suffix(2)) erases \(phone.store.erases - erasesBefore)")
            }
            await world.stop()
        }
    }

    // MARK: R6, a relay's authentication that ends while the outcome is not known

    static func linkUncertainAuth(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        var patient = TransportWorld.timing
        patient.publishTimeout = .seconds(60)
        patient.subscribeTimeout = .seconds(60)
        for (fault, code) in [(TransportDisk.Fault.after, "PK42"), (TransportDisk.Fault.before, "PK43")] {
            // One relay that asks for authentication and holds the answer.
            let world = TransportWorld(log: log, group: group, timing: patient)
            await world.start(relays: 1)
            guard world.servers.count == 1, await world.pairPhone() else {
                log.check("\(code) a world with one relay", false)
                await world.stop()
                continue
            }
            let server = world.servers[0]
            let phone = world.phones[0]
            _ = await server.withRelay { $0.faults.requireAuth = true; $0.faults.keepDeleted = true }
            await server.setFaults { $0.holdAuth = true }
            await server.dropConnections()
            let challenged = await transportEventually {
                let held = await server.heldAuthCount()
                let up = await phone.simulator.snapshot().relaysUp
                let other = await world.assistant.snapshot().relaysUp
                return held == 2 && up == 1 && other == 1
            }
            let text = "typed, then a forget was not known while the relay was authenticating (\(code))"
            _ = try? await phone.simulator.say(text)
            // The relay has read the text's wrap, and so refused it (it
            // authenticates nobody yet): from here on the text can reach
            // the relay only if the phone transmits it again. Without this
            // the check would also "fail" on bytes that left the phone
            // before the forget and were read by the relay after it had
            // authenticated the connection, which nobody can take back.
            let secret = world.stores.secret
            let now = world.clock.now().seconds
            let refused = await transportEventually(8) {
                let events = await server.publishedEvents()
                return events.contains { event in
                    guard let opened = try? GiftWrap.unwrap(event, recipient: secret, now: now, acceptSigner: { _ in true }) else { return false }
                    return opened.rumor.content.contains(text)
                }
            }
            // …and the phone has heard every refusal: its session keeps
            // what it was refused for the time after authentication.
            let waiting = await transportEventually(8) {
                guard let relay = await phone.simulator.relayStatus()?.relays.first else { return false }
                return relay.kept >= 1 && relay.unanswered == 0
            }
            let kept = refused && waiting
            phone.store.disk.fail(.app, fault)
            phone.store.disk.makeUnreadable(.app, true)
            let outcome = await phone.simulator.forget()
            // The relay authenticates now.
            await server.setFaults { $0.holdAuth = false }
            await server.releaseAuth()
            _ = await transportEventually { await world.assistant.snapshot().relaysUp == 1 }
            await transportPause(1.0)
            let left = await published(world, for: world.stores.secret)
            let noSet = await phone.simulator.relayStatus() == nil
            // The phone's connection, which was open, is closed: the relay
            // has the assistant's only.
            let open = await openConnections(world)
            let quiet = challenged && kept && outcome == .undetermined && noSet && open == 1 && !left.contains { $0.contains(text) }
                && !world.stores.texts.contains(text)
            phone.store.disk.makeUnreadable(.app, false)
            if fault == .after {
                let ended = await transportEventually(8) { await phone.simulator.snapshot().phase == .unpaired }
                await transportPause(0.8)
                let later = await published(world, for: world.stores.secret)
                log.check("\(code) a forget not known while a text waits for a relay's authentication (the save \(name(fault))): the relay authenticates, and the text is published neither then nor after the file said the pairing ended",
                          quiet && ended && !later.contains { $0.contains(text) } && !world.stores.texts.contains(text),
                          "challenged \(challenged) kept \(kept) outcome \(outcome) no set \(noSet) open \(open) ended \(ended) published meanwhile \(left.filter { $0.contains(text) }.count) later \(later.filter { $0.contains(text) }.count) accepted \(world.stores.texts.contains(text))")
            } else {
                let delivered = await transportEventually {
                    let snapshot = await phone.simulator.snapshot()
                    return snapshot.phase == .paired && snapshot.reconciled && world.stores.texts.last == text
                }
                await transportPause(0.4)
                log.check("\(code) the same when the save \(name(fault)): nothing is published while it is not known; when the file says the pairing stands, the text is delivered once",
                          quiet && delivered && world.stores.texts.filter { $0 == text }.count == 1,
                          "challenged \(challenged) kept \(kept) outcome \(outcome) no set \(noSet) open \(open) delivered \(delivered) published meanwhile \(left.filter { $0.contains(text) }.count) \(world.stores.texts.suffix(2))")
            }
            await world.stop()
        }
    }

    // MARK: R7, refused, taken, or not known yet

    static func linkOutcomes(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await uncertainWorld(log, group, "PK44", keep: false) else { return }
        let phone = world.phones[0]

        /// One request or text whose save fails with the file unreadable.
        func attempt(_ fault: TransportDisk.Fault, _ body: () async throws -> Void) async -> String {
            phone.store.disk.fail(.app, fault)
            phone.store.disk.makeUnreadable(.app, true)
            do {
                try await body()
                return "returned"
            } catch PhoneSimulator.Failure.undetermined {
                return "undetermined"
            } catch {
                return "refused \(error)"
            }
        }
        func settled() async -> Bool {
            await transportEventually {
                let snapshot = await phone.simulator.snapshot()
                return snapshot.phase == .paired && snapshot.reconciled && !snapshot.indeterminate && snapshot.unanswered == 0
            }
        }

        // A numbered request, committed.
        var told = determinations(phone).count
        let after = control(.command, "u-after", [.init("line", .string("/prune"))])
        var outcome = await attempt(.after) { if let after { try await phone.simulator.request(after) } }
        var snapshot = await phone.simulator.snapshot()
        // Meanwhile every further operation is refused before it writes.
        var second = "returned"
        do { try await phone.simulator.say("typed while the file could not be read") } catch PhoneSimulator.Failure.unreadable { second = "unreadable" } catch { second = "\(error)" }
        let third = await phone.simulator.forget()
        var again = "returned"
        if let after {
            do { try await phone.simulator.request(after) } catch PhoneSimulator.Failure.unreadable { again = "unreadable" } catch { again = "\(error)" }
        }
        await transportPause(0.5)
        let notYet = world.stores.effectRuns["u-after"] == nil
        phone.store.disk.makeUnreadable(.app, false)
        var ran = await transportEventually { world.stores.effectRuns["u-after"] == 1 }
        var calm = await settled()
        await transportPause(0.4)
        log.check("PK44 a numbered request whose save replaced the file and could not be read back is not refused and not said to be queued: it is not known, the app is told so, and then that it was taken; it runs once",
                  outcome == "undetermined" && snapshot.indeterminate && snapshot.undetermined == .request(id: "u-after") && notYet && ran && calm
                    && world.stores.effectRuns["u-after"] == 1 && Array(determinations(phone).dropFirst(told)) == ["request u-after true"]
                    && phone.store.disk.pendingFaults == 0,
                  "outcome \(outcome) \(snapshot) ran \(ran) \(determinations(phone))")
        log.check("PK44b while the file cannot be read a further text, a further request and a \"forget\" are refused before they write, and said to be refused: none of them happens later",
                  second == "unreadable" && third == .unreadable && again == "unreadable" && !world.stores.texts.contains("typed while the file could not be read")
                    && unpairedCount(phone) == 0 && world.stores.effectRuns["u-after"] == 1,
                  "say \(second) forget \(third) request \(again) \(world.stores.texts)")

        // A numbered request, not committed.
        told = determinations(phone).count
        let before = control(.command, "u-before", [.init("line", .string("/prune"))])
        outcome = await attempt(.before) { if let before { try await phone.simulator.request(before) } }
        snapshot = await phone.simulator.snapshot()
        phone.store.disk.makeUnreadable(.app, false)
        calm = await settled()
        await transportPause(0.5)
        let never = world.stores.effectRuns["u-before"] == nil
        let reported = Array(determinations(phone).dropFirst(told))
        // Told that it was not taken, the app may ask again, with the same id.
        var asked = false
        if let before { asked = (try? await phone.simulator.request(before)) != nil }
        ran = await transportEventually { world.stores.effectRuns["u-before"] == 1 }
        log.check("PK45 the same when the save failed before it changed the file: not known, then told that it was not taken; it does not run, until the app asks again",
                  outcome == "undetermined" && snapshot.undetermined == .request(id: "u-before") && calm && never && reported == ["request u-before false"]
                    && asked && ran && world.stores.effectRuns["u-before"] == 1,
                  "outcome \(outcome) never \(never) \(reported) asked \(asked) ran \(ran)")

        // A text, committed, then one that was not.
        _ = await settled()
        told = determinations(phone).count
        let kept = "a text whose save was not known and had been written"
        outcome = await attempt(.after) { try await phone.simulator.say(kept) }
        snapshot = await phone.simulator.snapshot()
        await transportPause(0.4)
        let held = !world.stores.texts.contains(kept)
        phone.store.disk.makeUnreadable(.app, false)
        let delivered = await transportEventually { world.stores.texts.last == kept }
        calm = await settled()
        await transportPause(0.4)
        log.check("PK46 a text whose save replaced the file and could not be read back is not known, not refused: nothing of it leaves meanwhile; then the app is told that it was taken, and it is delivered once",
                  outcome == "undetermined" && snapshot.undetermined == .text(kept) && held && delivered && calm
                    && world.stores.texts.filter { $0 == kept }.count == 1 && Array(determinations(phone).dropFirst(told)) == ["text \(kept) true"],
                  "outcome \(outcome) held \(held) delivered \(delivered) \(determinations(phone).suffix(1))")

        told = determinations(phone).count
        let dropped = "a text whose save was not known and had not been written"
        outcome = await attempt(.before) { try await phone.simulator.say(dropped) }
        phone.store.disk.makeUnreadable(.app, false)
        calm = await settled()
        await transportPause(0.6)
        log.check("PK47 the same when the save failed before it changed the file: not known, then told that it was not taken; it is never delivered",
                  outcome == "undetermined" && calm && !world.stores.texts.contains(dropped)
                    && Array(determinations(phone).dropFirst(told)) == ["text \(dropped) false"] && world.stores.texts.last == kept,
                  "outcome \(outcome) \(determinations(phone).suffix(1)) \(world.stores.texts.suffix(2))")
        await world.stop()
    }

    // MARK: The family: everything else a host does while its file cannot be read

    /// A wrap that was being worked on when the file stopped being
    /// readable is not dealt with: not deleted, not taken for a duplicate.
    static func linkSiblingWrap(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await uncertainWorld(log, group, "PK48", keep: false) else { return }
        let phone = world.phones[0]
        let device = await phone.simulator.snapshot().device ?? ""
        let emptied = await transportEventually { await storedIDs(world, for: device).isEmpty }
        // The save of the position fails and the file cannot be read back.
        phone.store.disk.fail(.app, .before, unreadable: true)
        let text = "posted when the position could not be written down"
        await world.assistant.post(text)
        let paused = await transportEventually(8) { await phone.simulator.snapshot().indeterminate }
        let atPause = await storedIDs(world, for: device)
        // Longer than the wait before deletions leave, and than a resend.
        await transportPause(0.8)
        let later = await storedIDs(world, for: device)
        let noSet = await phone.simulator.relayStatus() == nil
        phone.store.disk.makeUnreadable(.app, false)
        let resumed = await transportEventually {
            let texts = await said(phone)
            let stream = await world.stream()
            let snapshot = await phone.simulator.snapshot()
            return snapshot.phase == .paired && snapshot.reconciled && texts == ["old chat", text] && stream.acknowledged == stream.counter
        }
        let cleaned = await transportEventually { await storedIDs(world, for: device).isEmpty }
        log.check("PK48 an entry whose position could not be written down, with the file unreadable afterwards: the wrap that brought it is not asked to be deleted and no other is opened while it is not known; afterwards the entry is acknowledged once and the relays are asked to forget it",
                  emptied && paused && !atPause.isEmpty && atPause.isSubset(of: later) && noSet && resumed && cleaned,
                  "emptied \(emptied) paused \(paused) at pause \(atPause.count) kept \(atPause.intersection(later).count) no set \(noSet) resumed \(resumed) cleaned \(cleaned)")
        await world.stop()
    }

    /// Two entries are handed over together; the position of the first
    /// cannot be written down and the file cannot be read back.
    static func linkSiblingEntries(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        // The host of this phone opens at most one session in four
        // seconds: entries that arrive before the next one wait in the
        // link and are handed over together when it is reconciled.
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 2)
        guard await world.pairPhone(spacing: 4) else {
            log.check("PK58 pairing", false)
            await world.stop()
            return
        }
        let phone = world.phones[0]
        await world.assistant.post("old chat")
        _ = await transportEventually { await said(phone) == ["old chat"] }
        let assistant = await phone.simulator.snapshot().assistant
        // A first loss: the session after it is the host's, and starts the four seconds.
        await world.relaysDown()
        _ = await transportEventually { await phone.simulator.snapshot().relaysUp == 0 }
        await world.relaysUp()
        let again = await transportEventually { await phone.simulator.snapshot().reconciled }
        // A second loss, two posts, the relays back: the posts arrive
        // while the host waits for its next session.
        await world.relaysDown()
        _ = await transportEventually { await phone.simulator.snapshot().relaysUp == 0 }
        let disk = phone.store.disk
        phone.store.afterNextStore { disk.fail(.app, .before, unreadable: true) }
        await world.assistant.post("first of two")
        await world.assistant.post("second of two")
        await world.relaysUp()
        let sessions = await phone.simulator.snapshot().sessions
        let waited = await transportEventually(3) {
            let stream = await world.stream()
            let up = await phone.simulator.snapshot().relaysUp
            return up == 2 && stream.counter == 3
        }
        await transportPause(1.0)
        let held = await phone.simulator.snapshot()
        let together = again && waited && held.sessions == sessions && !held.reconciled && phone.store.texts(assistant) == ["old chat"]
        let paused = await transportEventually(10) { await phone.simulator.snapshot().indeterminate }
        await transportPause(0.5)
        let during = phone.store.texts(assistant)
        phone.store.disk.makeUnreadable(.app, false)
        let resumed = await transportEventually {
            let texts = await said(phone)
            let stream = await world.stream()
            let snapshot = await phone.simulator.snapshot()
            return snapshot.reconciled && texts == ["old chat", "first of two", "second of two"] && stream.acknowledged == stream.counter
        }
        log.check("PK58 of two entries handed over together, the second is not stored once the position of the first could not be written down and the file cannot be read: what the link said before is void; both come again and are acknowledged",
                  together && paused && during == ["old chat", "first of two"] && resumed,
                  "together \(together) paused \(paused) during \(during) resumed \(resumed) \(held)")

        // Removed on the computer; the phone's save of it fails before it
        // changes the file, which cannot be read back. The farewell is on
        // the relays once and is never made again.
        let unpairedBefore = unpairedCount(phone)
        _ = await transportEventually { await phone.simulator.snapshot().reconciled }
        phone.store.disk.fail(.app, .before, unreadable: true)
        if let device = await phone.simulator.snapshot().device, let key = try? LinkPublicKey(hex: device) { await world.assistant.unpair(key) }
        let unknown = await transportEventually(8) { await phone.simulator.snapshot().indeterminate }
        await transportPause(0.5)
        let noSet = await phone.simulator.relayStatus() == nil
        let told = unpairedCount(phone) == unpairedBefore
        phone.store.disk.makeUnreadable(.app, false)
        let learnt = await transportEventually(8) {
            let snapshot = await phone.simulator.snapshot()
            return snapshot.phase == .unpaired && !snapshot.indeterminate
        }
        log.check("PK59 a removal on the computer whose save on the phone failed and could not be read back is not taken for dealt with: its wrap is neither deleted nor remembered, and when the file can be read (it says paired) the phone learns of the removal from the same wrap",
                  unknown && noSet && told && learnt && unpairedCount(phone) == unpairedBefore + 1,
                  "unknown \(unknown) no set \(noSet) told early \(!told) learnt \(learnt) unpaired \(unpairedCount(phone) - unpairedBefore)")
        await world.stop()
    }

    /// The file stops being readable while a pairing waits for its answer.
    static func linkSiblingPairing(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        for (fault, code) in [(TransportDisk.Fault.after, "PK49"), (TransportDisk.Fault.before, "PK50")] {
            let world = TransportWorld(log: log, group: group)
            await world.start(relays: 2)
            let phone = world.makePhone()
            world.phones.append(phone)
            await phone.simulator.start()
            // The save of the pairing request passes; the save of the
            // assistant's answer fails and the file cannot be read back.
            phone.store.disk.fail(.app, fault, skipping: 1, unreadable: true)
            var asked = false
            if let code = await world.assistant.pairingCode(relays: world.addresses) {
                asked = (try? await phone.simulator.pair(payload: code)) != nil
            }
            let paused = await transportEventually(8) { await phone.simulator.snapshot().indeterminate }
            let listed = await transportEventually { await world.assistant.snapshot().devices.count == 1 }
            await transportPause(0.6)
            let noSet = await phone.simulator.relayStatus() == nil
            let open = await openConnections(world)
            let quiet = asked && paused && listed && noSet && open == 2 && pairedCount(phone) == 0 && unpairedCount(phone) == 0
            phone.store.disk.makeUnreadable(.app, false)
            if fault == .after {
                let joined = await transportEventually {
                    let snapshot = await phone.simulator.snapshot()
                    return snapshot.phase == .paired && snapshot.reconciled
                }
                await world.assistant.post("after the pairing was read")
                let shown = await transportEventually { await said(phone) == ["after the pairing was read"] }
                log.check("\(code) the save of a pairing's answer \(name(fault)), with the file unreadable afterwards: no connection while it is not known; the file says paired, the app is told once, the session opens",
                          quiet && joined && shown && pairedCount(phone) == 1 && unpairedCount(phone) == 0,
                          "asked \(asked) paused \(paused) listed \(listed) no set \(noSet) open \(open) joined \(joined) paired \(pairedCount(phone))")
            } else {
                let ended = await transportEventually(8) {
                    let snapshot = await phone.simulator.snapshot()
                    return snapshot.phase == .unpaired && !snapshot.indeterminate
                }
                await transportPause(0.4)
                let closed = await phone.simulator.relayStatus() == nil
                // The phone can be paired anew.
                var anew = false
                if let code = await world.assistant.pairingCode(relays: world.addresses), (try? await phone.simulator.pair(payload: code)) != nil {
                    anew = await transportEventually { await phone.simulator.snapshot().reconciled }
                }
                log.check("\(code) the same when the save \(name(fault)): no connection while it is not known; the file says not paired, the app is never told it was, and the phone can be paired anew",
                          quiet && ended && closed && anew && pairedCount(phone) == 1,
                          "asked \(asked) paused \(paused) no set \(noSet) open \(open) ended \(ended) anew \(anew) paired \(pairedCount(phone))")
            }
            await world.stop()
        }
    }

    /// The file a phone starts over names an assistant and relays, and no
    /// pairing: a pairing request that was never answered.
    static func linkSiblingUnanswered(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 2)
        let phone = world.makePhone()
        world.phones.append(phone)
        await phone.simulator.start()
        await world.relaysDown()
        _ = await transportEventually { await world.assistant.snapshot().relaysUp == 0 }
        var asked = false
        if let code = await world.assistant.pairingCode(relays: world.addresses) {
            asked = (try? await phone.simulator.pair(payload: code)) != nil
        }
        let named = phone.store.disk.text(.app).contains("ws://127.0.0.1")
        await world.restartPhone()
        await world.relaysUp()
        _ = await transportEventually { await world.assistant.snapshot().relaysUp == 2 }
        await transportPause(0.6)
        let snapshot = await world.phones[0].simulator.snapshot()
        let noSet = await world.phones[0].simulator.relayStatus() == nil
        let open = await openConnections(world)
        let devices = await world.assistant.snapshot().devices.count
        log.check("PK60 a phone started over a file that names relays and no pairing (a pairing request that was never answered) dials nothing: relays are dialled for a pairing the file has, and for nothing else",
                  asked && named && snapshot.phase == .unpaired && noSet && open == 2 && devices == 0,
                  "asked \(asked) named \(named) \(snapshot.phase) no set \(noSet) open \(open) devices \(devices)")
        await world.stop()
    }

    /// "Forget" succeeded; the record that the chat was erased could not
    /// be written and the file cannot be read back.
    static func linkSiblingErase(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        for (fault, code) in [(TransportDisk.Fault.after, "PK51"), (TransportDisk.Fault.before, "PK52")] {
            guard let world = await uncertainWorld(log, group, code) else { continue }
            let phone = world.phones[0]
            let assistant = await phone.simulator.snapshot().assistant
            let erasesBefore = phone.store.erases
            phone.store.disk.fail(.app, fault, skipping: 1, unreadable: true)
            let outcome = await phone.simulator.forget()
            let first = await phone.simulator.snapshot()
            let noSet = await phone.simulator.relayStatus() == nil
            await transportPause(0.6)
            // The forgetting itself was written and read: it is known.
            let known = outcome == .ended && first.indeterminate && unpairedCount(phone) == 1 && determinations(phone).isEmpty
                && phone.store.texts(assistant).isEmpty && noSet && phone.store.erases == erasesBefore + 1
            phone.store.disk.makeUnreadable(.app, false)
            let done = await transportEventually(8) {
                let snapshot = await phone.simulator.snapshot()
                return snapshot.phase == .unpaired && !snapshot.indeterminate && !snapshot.mustErase && snapshot.eraseFailures == 0
            }
            await transportPause(0.3)
            // Written down after all: nothing more to do. Not written
            // down: the duty is still in the file, and is done again.
            let erases = phone.store.erases - erasesBefore
            log.check("\(code) a forget that was saved, whose record of the erased chat \(name(fault)) with the file unreadable afterwards: the pairing is known to have ended, nothing is erased from memory's list while the file cannot be read, and the duty is settled from the file",
                      known && done && erases == (fault == .after ? 1 : 2) && unpairedCount(phone) == 1 && determinations(phone).isEmpty,
                      "outcome \(outcome) known \(known) done \(done) erases \(erases) \(first)")
            await world.stop()
        }
    }

    /// The app is killed while the outcome of a "forget" is not known.
    static func linkSiblingRestart(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        for (fault, code) in [(TransportDisk.Fault.after, "PK53"), (TransportDisk.Fault.before, "PK54")] {
            guard let world = await uncertainWorld(log, group, code) else { continue }
            var phone = world.phones[0]
            let assistant = await phone.simulator.snapshot().assistant
            await world.relaysDown()
            _ = await transportEventually { await phone.simulator.snapshot().relaysUp == 0 }
            let text = "typed before a forget that was not known when the app was killed (\(code))"
            _ = try? await phone.simulator.say(text)
            phone.store.disk.fail(.app, fault)
            phone.store.disk.makeUnreadable(.app, true)
            let outcome = await phone.simulator.forget()
            await world.restartPhone()
            phone = world.phones[0]
            await world.relaysUp()
            _ = await transportEventually { await world.assistant.snapshot().relaysUp == 2 }
            await transportPause(0.8)
            let during = await phone.simulator.snapshot()
            let noSet = await phone.simulator.relayStatus() == nil
            let open = await openConnections(world)
            let left = await published(world, for: world.stores.secret)
            let quiet = outcome == .undetermined && during.indeterminate && noSet && open == 2 && !left.contains { $0.contains(text) }
                && phone.store.texts(assistant) == ["old chat"]
            phone.store.disk.makeUnreadable(.app, false)
            if fault == .after {
                let ended = await transportEventually(8) {
                    let snapshot = await phone.simulator.snapshot()
                    return snapshot.phase == .unpaired && !snapshot.mustErase && phone.store.texts(assistant).isEmpty
                }
                await transportPause(0.6)
                let later = await published(world, for: world.stores.secret)
                log.check("\(code) the app is killed while a forget (whose save \(name(fault))) is not known, and starts with the file still unreadable: no connection, nothing published; the file then says the pairing ended, the chat is erased, the text never leaves",
                          quiet && ended && !later.contains { $0.contains(text) } && !world.stores.texts.contains(text),
                          "outcome \(outcome) no set \(noSet) open \(open) ended \(ended) \(during)")
            } else {
                let back = await transportEventually {
                    let snapshot = await phone.simulator.snapshot()
                    return snapshot.phase == .paired && snapshot.reconciled && world.stores.texts.last == text
                }
                await transportPause(0.3)
                log.check("\(code) the same when the save \(name(fault)): the file then says the pairing stands, and the text that was in it is delivered once",
                          quiet && back && world.stores.texts.filter { $0 == text }.count == 1 && phone.store.texts(assistant) == ["old chat"],
                          "outcome \(outcome) no set \(noSet) open \(open) back \(back) \(world.stores.texts.suffix(2))")
            }
            await world.stop()
        }
    }

    /// A phone that ticks once an hour, paired through one relay: what
    /// the host does, it does in the step that asks for it, or not at all.
    static func slowWorld(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ code: String, keep: Bool) async -> TransportWorld? {
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 1)
        if keep {
            for server in world.servers { _ = await server.withRelay { $0.faults.keepDeleted = true } }
        }
        let phone = world.makePhone(tick: 3_600_000)
        world.phones.append(phone)
        await phone.simulator.start()
        var joined = false
        if let code = await world.assistant.pairingCode(relays: world.addresses), (try? await phone.simulator.pair(payload: code)) != nil {
            joined = await transportEventually { await phone.simulator.snapshot().reconciled }
        }
        guard world.servers.count == 1, joined else {
            log.check("\(code) a phone that ticks once an hour pairs", false)
            await world.stop()
            return nil
        }
        await transportPause(0.4)
        return world
    }

    /// The file stops being readable in the host's own upkeep (the number
    /// of the session it opens when the relay returns cannot be written),
    /// and when the app is started again over a running relay set.
    static func linkSiblingUpkeep(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        for (fault, code) in [(TransportDisk.Fault.after, "PK61"), (TransportDisk.Fault.before, "PK62")] {
            // (The relay forgets what it is asked to delete: when it
            // returns it has nothing for the phone, so nothing arrives
            // that would make the host take another step.)
            guard let world = await slowWorld(log, group, code, keep: false) else { continue }
            let phone = world.phones[0]
            let device = await phone.simulator.snapshot().device ?? ""
            let emptied = await transportEventually { await storedIDs(world, for: device).isEmpty }
            await world.relaysDown()
            let down = await transportEventually { await phone.simulator.snapshot().relaysUp == 0 }
            let sessions = await phone.simulator.snapshot().sessions
            phone.store.disk.fail(.app, fault, unreadable: true)
            await world.relaysUp()
            let unknown = await transportEventually(8) { await phone.simulator.snapshot().indeterminate }
            _ = await transportEventually { await world.assistant.snapshot().relaysUp == 1 }
            await transportPause(0.4)
            let noSet = await phone.simulator.relayStatus() == nil
            let open = await openConnections(world)
            phone.store.disk.makeUnreadable(.app, false)
            await phone.simulator.openSession()
            let back = await transportEventually {
                let snapshot = await phone.simulator.snapshot()
                return snapshot.phase == .paired && snapshot.reconciled && snapshot.sessions > sessions
            }
            log.check("\(code) the number of the session the host opens when the relay returns cannot be written (the save \(name(fault))) and the file cannot be read back: the relay set is ended in that very step, with no tick; the app's return reads the file and the session opens",
                      emptied && down && unknown && noSet && open == 1 && back,
                      "emptied \(emptied) down \(down) unknown \(unknown) no set \(noSet) open \(open) back \(back)")
            await world.stop()
        }

        guard let world = await slowWorld(log, group, "PK63", keep: true) else { return }
        let phone = world.phones[0]
        await world.relaysDown()
        _ = await transportEventually { await phone.simulator.snapshot().relaysUp == 0 }
        let text = "typed before the app was started again over a file it could not read"
        _ = try? await phone.simulator.say(text)
        let waiting = await phone.simulator.relayStatus()?.waiting ?? 0
        phone.store.disk.makeUnreadable(.app, true)
        await phone.simulator.start()
        let noSet = await phone.simulator.relayStatus() == nil
        await world.relaysUp()
        _ = await transportEventually { await world.assistant.snapshot().relaysUp == 1 }
        await transportPause(0.6)
        let open = await openConnections(world)
        let left = await published(world, for: world.stores.secret)
        phone.store.disk.makeUnreadable(.app, false)
        await phone.simulator.openSession()
        let delivered = await transportEventually {
            let snapshot = await phone.simulator.snapshot()
            return snapshot.phase == .paired && snapshot.reconciled && world.stores.texts.last == text
        }
        log.check("PK63 the app is started again while its relay set runs, over a file it cannot read now: the set is ended at once and what waited is not published; read again, the pairing stands and the text is delivered once",
                  waiting >= 1 && noSet && open == 1 && !left.contains { $0.contains(text) } && delivered
                    && world.stores.texts.filter { $0 == text }.count == 1 && pairedCount(phone) == 1,
                  "waiting \(waiting) no set \(noSet) open \(open) published \(left.filter { $0.contains(text) }.count) delivered \(delivered) paired \(pairedCount(phone))")
        await world.stop()
    }

    // MARK: The assistant's host

    static func linkAssistantUncertain(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        for (fault, code) in [(TransportDisk.Fault.after, "PK55"), (TransportDisk.Fault.before, "PK56")] {
            guard let world = await uncertainWorld(log, group, code) else { continue }
            let phone = world.phones[0]
            let device = await phone.simulator.snapshot().device ?? ""
            var secret: LinkSecretKey?
            if case .value(let stored) = phone.store.loadKey() { secret = stored }
            await world.relaysDown()
            _ = await transportEventually {
                let up = await world.assistant.snapshot().relaysUp
                let other = await phone.simulator.snapshot().relaysUp
                return up == 0 && other == 0
            }
            let text = "posted, then the removal of the phone was not known (\(code))"
            await world.assistant.post(text)
            let recoveries = await world.assistant.recoveryCount()
            world.stores.disk.fail(.pairings, fault)
            var removed = true
            var noSet = false
            if let key = try? LinkPublicKey(hex: device) {
                // Read in the removal's own turn of the host: its next tick
                // may already recover the link (the failed save is behind
                // the files then) and make a set again.
                let ended = await world.assistant.unpairReportingSet(key)
                removed = ended.removed
                noSet = ended.noSet
            }
            await world.relaysUp()
            let recovered = await transportEventually { await world.assistant.recoveryCount() == recoveries + 1 }
            if fault == .after {
                _ = await transportEventually { await world.assistant.snapshot().relaysUp == 2 }
                await transportPause(1.0)
                var left: [String] = []
                if let secret { left = await published(world, for: secret) }
                let devices = await world.assistant.snapshot().devices.count
                let shown = await said(phone)
                log.check("\(code) the assistant removes a phone and the save \(name(fault)): the host ends its connections at once and recovers the link from its files; the post that waited for the phone is never published",
                          !removed && noSet && recovered && secret != nil && devices == 0 && !left.contains { $0.contains(text) } && !shown.contains(text),
                          "removed \(removed) no set \(noSet) recovered \(recovered) devices \(devices) published \(left.filter { $0.contains(text) }.count)")
            } else {
                let delivered = await transportEventually { await said(phone).last == text }
                let devices = await world.assistant.snapshot().devices.count
                log.check("\(code) the same when the save \(name(fault)): the files say the phone is still paired, and the post is delivered",
                          !removed && noSet && recovered && devices == 1 && delivered,
                          "removed \(removed) no set \(noSet) recovered \(recovered) devices \(devices) delivered \(delivered)")
            }
            await world.stop()
        }

        // A file of the assistant that cannot be read at the start.
        guard let world = await uncertainWorld(log, group, "PK57", keep: false) else { return }
        let phone = world.phones[0]
        await world.assistant.stop()
        world.stores.disk.makeUnreadable(.pairings, true)
        world.assistant = TransportAssistant(stores: world.stores, loop: group.next(), clock: world.clock, timing: world.timing)
        await world.assistant.start(relays: world.endpoints)
        let text = "typed while the assistant's file could not be read"
        _ = try? await phone.simulator.say(text)
        let key = world.stores.secret.publicKey.hex
        let arrived = await transportEventually { await !storedIDs(world, for: key).isEmpty }
        await transportPause(0.8)
        let noSet = await world.assistant.relayStatus() == nil
        let made = await world.assistant.relaySetsMade()
        let open = await openConnections(world)
        let kept = await !storedIDs(world, for: key).isEmpty
        let paused = await world.assistant.snapshot().phase == .paused(.pairings)
        world.stores.disk.makeUnreadable(.pairings, false)
        let accepted = await transportEventually { world.stores.texts.last == text }
        let cleaned = await transportEventually { await storedIDs(world, for: key).isEmpty }
        let ready = await world.assistant.snapshot().phase == .ready
        log.check("PK57 an assistant whose file cannot be read at the start dials nothing and consumes nothing: what a phone publishes stays on the relays; read again, the link is recovered and the text is accepted once",
                  arrived && noSet && made == 0 && open == 2 && kept && paused && !world.stores.texts.dropLast().contains(text) && accepted && cleaned && ready,
                  "arrived \(arrived) no set \(noSet) made \(made) open \(open) kept \(kept) paused \(paused) accepted \(accepted) cleaned \(cleaned)")
        await world.stop()
    }
}
