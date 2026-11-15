import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Groups `link-entries` and `link-assistant-entries` (stage S4, corrections
// after the third review, findings R9, R10 and R11 and their family): every
// entry of a host asks what it knows before its first effect. On the phone:
// a pairing asked while the device key cannot be read erases nothing and
// replaces no key; while the key cannot be read the host holds no started
// link at all; starting again ends the relay set there was. On the
// assistant's laboratory host: work that was kept for later runs one piece
// at a time, each only while the files are known; starting again ends the
// former relay set and ticker before anything is read.

extension PhoneTransportSelftest {
    static func linkEntries(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await linkEntriesPairUnpaired(log, group)
        await linkEntriesPairPairing(log, group)
        await linkEntriesKey(log, group)
        await linkEntriesStartPaired(log, group)
        await linkEntriesStartPairing(log, group)
        await linkEntriesStopped(log, group)
    }

    /// The app is stopped while its ticker sleeps. Ending a sleeping
    /// ticker wakes it, and what it does next is a tick: one that begins
    /// after `stop()` set its mark. The phone ticks once an hour here, so
    /// that tick is the only one. The link's file could not be read when
    /// the app was started again and can be read now, and the time to
    /// read it again has come: a tick of a running host would read it,
    /// find the pairing and dial.
    static func linkEntriesStopped(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await slowWorld(log, group, "PK76", keep: true) else { return }
        let phone = world.phones[0]
        phone.store.disk.makeUnreadable(.app, true)
        await phone.simulator.start()
        let before = await phone.simulator.snapshot()
        let noSet = await phone.simulator.relayStatus() == nil
        phone.store.disk.makeUnreadable(.app, false)
        world.clock.advance(seconds: 600)
        let gone = await transportEventually(8) { await world.servers[0].currentStats().open == 1 }
        let accepted = await world.servers[0].currentStats().accepted
        await phone.simulator.stop()
        await transportPause(0.6)
        let after = await phone.simulator.snapshot()
        let stillNoSet = await phone.simulator.currentSet() == nil
        let dialled = await world.servers[0].currentStats().accepted - accepted
        log.check("PK76 the app is stopped while its ticker sleeps: the tick that wakes for it does nothing. The file it could read again is not read, no relay set is made and no relay is dialled",
                  before.indeterminate && noSet && gone && after.indeterminate && after.ticks == before.ticks && stillNoSet && dialled == 0,
                  "unknown \(before.indeterminate)/\(after.indeterminate) ticks \(before.ticks)/\(after.ticks) no set \(noSet)/\(stillNoSet) dialled \(dialled)")
        await world.stop()
    }

    static func linkAssistantEntries(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await linkAssistantHeldDormant(log, group)
        await linkAssistantHeldBatch(log, group)
        await linkAssistantStartUnreadable(log, group)
        await linkAssistantStartReadable(log, group)
    }

    /// What a pairing came to.
    private static func pairing(_ phone: TransportPhone, _ code: String?) async -> String {
        guard let code else { return "no code" }
        do {
            try await phone.simulator.pair(payload: code)
            return "returned"
        } catch PhoneSimulator.Failure.unreadable {
            return "unreadable"
        } catch {
            return "\(error)"
        }
    }

    private static func storedKey(_ phone: TransportPhone) -> String? {
        if case .value(let key) = phone.store.loadKey() { return key.publicKey.hex }
        return nil
    }

    // MARK: R9, a pairing asked while the device key cannot be read

    /// From a phone that is not paired, with a stored key and a chat an
    /// earlier pairing left.
    static func linkEntriesPairUnpaired(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await uncertainWorld(log, group, "PK64", keep: false) else { return }
        let phone = world.phones[0]
        let assistant = await phone.simulator.snapshot().assistant
        // Removed on the computer: not paired any more, the chat stays.
        if let device = await phone.simulator.snapshot().device, let key = try? LinkPublicKey(hex: device) { await world.assistant.unpair(key) }
        let unpaired = await transportEventually(8) {
            let snapshot = await phone.simulator.snapshot()
            return snapshot.phase == .unpaired && !snapshot.indeterminate
        }
        let keyBefore = storedKey(phone)
        let erases = phone.store.erases
        phone.store.makeKeyUnreadable(true)
        await phone.simulator.start()
        let first = await phone.simulator.snapshot()
        let saves = phone.store.disk.saveCount
        let code = await world.assistant.pairingCode(relays: world.addresses)
        let outcome = await pairing(phone, code)
        let noSet = await phone.simulator.relayStatus() == nil
        let after = await phone.simulator.snapshot()
        let untouched = phone.store.erases == erases && phone.store.texts(assistant) == ["old chat"] && phone.store.disk.saveCount == saves
        phone.store.makeKeyUnreadable(false)
        let sameKey = keyBefore != nil && storedKey(phone) == keyBefore
        log.check("PK64 a pairing asked while the device key cannot be read (the phone was not paired) is refused as unreadable before anything is done: no chat is erased, the key is not replaced, nothing is saved, no relay is dialled",
                  unpaired && first.indeterminate && outcome == "unreadable" && noSet && after.indeterminate && untouched && sameKey,
                  "unpaired \(unpaired) \(first.phase)/\(first.indeterminate) outcome \(outcome) no set \(noSet) erases \(phone.store.erases - erases) chat \(phone.store.texts(assistant)) saves \(phone.store.disk.saveCount - saves) same key \(sameKey)")
        // The key can be read again: the same code pairs the phone.
        await phone.simulator.openSession()
        let again = await pairing(phone, code)
        let joined = await transportEventually { await phone.simulator.snapshot().reconciled }
        log.check("PK64b and when the key can be read again the pairing is taken: a new key, an empty chat",
                  again == "returned" && joined && storedKey(phone) != keyBefore && phone.store.erases == erases + 1,
                  "again \(again) joined \(joined) erases \(phone.store.erases - erases)")
        await world.stop()
    }

    /// From a phone whose pairing request waits for its answer.
    static func linkEntriesPairPairing(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 2)
        let phone = world.makePhone()
        world.phones.append(phone)
        await phone.simulator.start()
        await world.relaysDown()
        _ = await transportEventually { await world.assistant.snapshot().relaysUp == 0 }
        let asked = await pairing(phone, await world.assistant.pairingCode(relays: world.addresses))
        let waits = await phone.simulator.snapshot().phase == .pairing
        let keyBefore = storedKey(phone)
        let erases = phone.store.erases
        phone.store.makeKeyUnreadable(true)
        await phone.simulator.start()
        let first = await phone.simulator.snapshot()
        let saves = phone.store.disk.saveCount
        let code = await world.assistant.pairingCode(relays: world.addresses)
        let outcome = await pairing(phone, code)
        let noSet = await phone.simulator.relayStatus() == nil
        await world.relaysUp()
        _ = await transportEventually { await world.assistant.snapshot().relaysUp == 2 }
        await transportPause(0.8)
        let devices = await world.assistant.snapshot().devices.count
        let open = await openConnections(world)
        let untouched = phone.store.erases == erases && phone.store.disk.saveCount == saves
        phone.store.makeKeyUnreadable(false)
        let sameKey = keyBefore != nil && storedKey(phone) == keyBefore
        log.check("PK65 the same from a phone whose pairing request waited for its answer: refused as unreadable, the key of that request is not replaced, and nothing of either pairing reaches the assistant",
                  asked == "returned" && waits && first.indeterminate && outcome == "unreadable" && noSet && untouched && sameKey && devices == 0 && open == 2,
                  "asked \(asked) waits \(waits) \(first.phase)/\(first.indeterminate) outcome \(outcome) no set \(noSet) erases \(phone.store.erases - erases) saves \(phone.store.disk.saveCount - saves) same key \(sameKey) devices \(devices) open \(open)")
        await phone.simulator.openSession()
        let again = await pairing(phone, code)
        let joined = await transportEventually { await phone.simulator.snapshot().reconciled }
        let listed = await world.assistant.snapshot().devices.count
        log.check("PK65b and when the key can be read again the phone pairs", again == "returned" && joined && listed == 1, "again \(again) joined \(joined) devices \(listed)")
        await world.stop()
    }

    // MARK: Every entry of the phone's host while the device key cannot be read

    static func linkEntriesKey(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await uncertainWorld(log, group, "PK66", keep: false) else { return }
        let phone = world.phones[0]
        let assistant = await phone.simulator.snapshot().assistant
        let sessions = await phone.simulator.snapshot().sessions
        phone.store.makeKeyUnreadable(true)
        await phone.simulator.start()
        let first = await phone.simulator.snapshot()
        let noSet = await phone.simulator.relayStatus() == nil
        log.check("PK66 a phone started again over a device key it cannot read holds no started link: whatever the link held in memory is not there to be acted on, and there is no relay set",
                  first.indeterminate && first.phase == .idle && !first.reconciled && first.unanswered == 0 && first.relaysUp == 0 && noSet,
                  "\(first.phase) indeterminate \(first.indeterminate) reconciled \(first.reconciled) no set \(noSet)")
        let saves = phone.store.disk.saveCount
        let erases = phone.store.erases
        let typed = "typed while the device key could not be read"
        var spoken = "returned"
        do { try await phone.simulator.say(typed) } catch PhoneSimulator.Failure.unreadable { spoken = "unreadable" } catch { spoken = "\(error)" }
        var requested = "returned"
        if let command = control(.command, "k-unread", [.init("line", .string("/prune"))]) {
            do { try await phone.simulator.request(command) } catch PhoneSimulator.Failure.unreadable { requested = "unreadable" } catch { requested = "\(error)" }
        }
        let forgotten = await phone.simulator.forget()
        // The app comes to the foreground, time passes, the host ticks.
        await phone.simulator.openSession()
        world.clock.advance(seconds: 6)
        let ticks = await phone.simulator.snapshot().ticks
        let ticked = await transportEventually(8) { await phone.simulator.snapshot().ticks >= ticks + 2 }
        let during = await phone.simulator.snapshot()
        let stillNoSet = await phone.simulator.relayStatus() == nil
        let open = await openConnections(world)
        log.check("PK66b while the key cannot be read a text, a request and a \"forget\" are refused as unreadable, and neither they nor the app's return nor a tick writes, erases, dials or opens a session",
                  spoken == "unreadable" && requested == "unreadable" && forgotten == .unreadable && ticked && during.indeterminate && during.phase == .idle
                    && stillNoSet && open == 2 && phone.store.disk.saveCount == saves && phone.store.erases == erases && during.sessions == sessions
                    && phone.store.texts(assistant) == ["old chat"],
                  "say \(spoken) request \(requested) forget \(forgotten) ticked \(ticked) \(during.phase) open \(open) saves \(phone.store.disk.saveCount - saves) erases \(phone.store.erases - erases) sessions \(during.sessions - sessions)")
        phone.store.makeKeyUnreadable(false)
        await phone.simulator.openSession()
        await world.assistant.post("after the key was read")
        let back = await transportEventually {
            let snapshot = await phone.simulator.snapshot()
            let texts = await said(phone)
            return snapshot.phase == .paired && snapshot.reconciled && texts == ["old chat", "after the key was read"]
        }
        await transportPause(0.4)
        log.check("PK66c read again, the pairing stands as the file has it: the app is not told of a pairing or of its end, nothing that was refused happens, and the exchange goes on",
                  back && pairedCount(phone) == 1 && unpairedCount(phone) == 0 && !world.stores.texts.contains(typed) && world.stores.effectRuns["k-unread"] == nil
                    && determinations(phone).isEmpty,
                  "back \(back) paired \(pairedCount(phone)) unpaired \(unpairedCount(phone)) \(world.stores.texts) \(determinations(phone))")
        await world.stop()
    }

    // MARK: Starting again while a relay set runs, over files that can be read

    static func linkEntriesStartPaired(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await uncertainWorld(log, group, "PK67", keep: false) else { return }
        let phone = world.phones[0]
        await world.relaysDown()
        _ = await transportEventually { await phone.simulator.snapshot().relaysUp == 0 }
        let text = "typed before the app was started again"
        _ = try? await phone.simulator.say(text)
        let former = await phone.simulator.currentSet()
        let waiting = await former?.status().waiting ?? 0
        await phone.simulator.start()
        let current = await phone.simulator.currentSet()
        let left = await former?.status()
        let snapshot = await phone.simulator.snapshot()
        await world.relaysUp()
        let delivered = await transportEventually {
            let snapshot = await phone.simulator.snapshot()
            return snapshot.phase == .paired && snapshot.reconciled && world.stores.texts.last == text
        }
        await transportPause(0.5)
        log.check("PK67 an app started again while its relay set runs (everything can be read) ends that set and makes a new one for the pairing the file has: what waited in the old set is gone with it, and the text the file holds is delivered once",
                  waiting >= 1 && former != nil && current != nil && former !== current && left?.waiting == 0 && snapshot.phase == .paired
                    && delivered && world.stores.texts.filter { $0 == text }.count == 1 && pairedCount(phone) == 1 && unpairedCount(phone) == 0,
                  "waiting \(waiting) replaced \(former != nil && current != nil && former !== current) left \(String(describing: left?.waiting)) delivered \(delivered) paired \(pairedCount(phone))")
        await world.stop()
    }

    static func linkEntriesStartPairing(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 2)
        let phone = world.makePhone()
        world.phones.append(phone)
        await phone.simulator.start()
        await world.relaysDown()
        _ = await transportEventually { await world.assistant.snapshot().relaysUp == 0 }
        let asked = await pairing(phone, await world.assistant.pairingCode(relays: world.addresses))
        let waits = await transportEventually(8) { await (phone.simulator.relayStatus()?.waiting ?? 0) >= 1 }
        // Started again: an unanswered pairing does not outlive the
        // link's start from its file, and neither does its relay set.
        await phone.simulator.start()
        let snapshot = await phone.simulator.snapshot()
        let noSet = await phone.simulator.relayStatus() == nil
        await world.relaysUp()
        _ = await transportEventually { await world.assistant.snapshot().relaysUp == 2 }
        await transportPause(0.8)
        let devices = await world.assistant.snapshot().devices.count
        let open = await openConnections(world)
        log.check("PK68 an app started again while a pairing request waits to be published: the link forgets the unanswered pairing, and the relay set that held the request is ended with it; the request never reaches the assistant",
                  asked == "returned" && waits && snapshot.phase == .unpaired && !snapshot.indeterminate && noSet && devices == 0 && open == 2,
                  "asked \(asked) waits \(waits) \(snapshot.phase) no set \(noSet) devices \(devices) open \(open)")
        let again = await pairing(phone, await world.assistant.pairingCode(relays: world.addresses))
        let joined = await transportEventually { await phone.simulator.snapshot().reconciled }
        log.check("PK68b and the phone can be paired anew", again == "returned" && joined, "again \(again) joined \(joined)")
        await world.stop()
    }

    // MARK: R10, work the assistant's host kept for later

    /// The states the phone was told for one request, in order.
    private static func told(_ phone: TransportPhone, _ id: String) -> [String] {
        phone.reports.reports.compactMap { report in
            if case .outcome(let itemID, let state, _, _, _) = report, itemID == id { return state }
            return nil
        }
    }

    private static func command(_ phone: TransportPhone, _ id: String) async -> Bool {
        guard let message = control(.command, id, [.init("line", .string("/prune"))]) else { return false }
        return (try? await phone.simulator.request(message)) != nil
    }

    /// Released when the files are already not known.
    static func linkAssistantHeldDormant(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        for (fault, code) in [(TransportDisk.Fault.after, "PK70"), (TransportDisk.Fault.before, "PK71")] {
            guard let world = await uncertainWorld(log, group, code, keep: false) else { continue }
            let phone = world.phones[0]
            let device = await phone.simulator.snapshot().device ?? ""
            await world.assistant.hold(true)
            let id = "held-\(code)"
            let sent = await command(phone, id)
            let admitted = await transportEventually(8) { await world.assistant.heldCount() == 1 }
            let recoveries = await world.assistant.recoveryCount()
            world.stores.disk.fail(.pairings, fault, unreadable: true)
            var removed = true
            if let key = try? LinkPublicKey(hex: device) { removed = await world.assistant.unpair(key) }
            let noSet = await world.assistant.relayStatus() == nil
            let failures = world.stores.disk.failedSaves
            let saves = world.stores.disk.saveCount
            await world.assistant.hold(false)
            let ranAtRelease = world.stores.effectRuns[id] ?? 0
            await transportPause(0.5)
            let ranUnknown = world.stores.effectRuns[id] ?? 0
            let quiet = world.stores.disk.saveCount == saves && world.stores.disk.failedSaves == failures
            world.stores.disk.makeUnreadable(.pairings, false)
            let recovered = await transportEventually { await world.assistant.recoveryCount() == recoveries + 1 }
            await transportPause(1.0)
            let ranLater = world.stores.effectRuns[id] ?? 0
            let devices = await world.assistant.snapshot().devices.count
            // What was kept lived in memory only. After the recovery it is
            // where a restart of the process would have left it: admitted
            // in the receipts, not run, and not run from memory now. (A
            // production host keeps admitted work durably: stage S5a.)
            let expected = fault == .after ? 0 : 1
            log.check("\(code) a request kept for later is not run when it is released while the files are not known (a removal whose save \(name(fault))): nothing runs and nothing is written from memory, then or after the recovery, which finds the phone \(expected == 0 ? "removed" : "still paired")",
                      sent && admitted && !removed && noSet && ranAtRelease == 0 && ranUnknown == 0 && quiet && failures == 1 && recovered
                        && ranLater == 0 && devices == expected && told(phone, id).allSatisfy { $0 == "accepted" },
                      "sent \(sent) admitted \(admitted) removed \(removed) no set \(noSet) runs \(ranAtRelease)/\(ranUnknown)/\(ranLater) quiet \(quiet) failures \(failures) recovered \(recovered) devices \(devices) told \(told(phone, id))")
            await world.stop()
        }
    }

    /// Two requests released together; the save of the first one's result
    /// reports a failure and the file cannot be read back.
    static func linkAssistantHeldBatch(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        for (fault, code) in [(TransportDisk.Fault.after, "PK72"), (TransportDisk.Fault.before, "PK73")] {
            guard let world = await uncertainWorld(log, group, code, keep: false) else { continue }
            let phone = world.phones[0]
            await world.assistant.hold(true)
            let first = "first-\(code)"
            let second = "second-\(code)"
            let sentFirst = await command(phone, first)
            let one = await transportEventually(8) { await world.assistant.heldCount() == 1 }
            let sentSecond = await command(phone, second)
            let two = await transportEventually(8) { await world.assistant.heldCount() == 2 }
            let recoveries = await world.assistant.recoveryCount()
            world.stores.disk.fail(.outbox, fault, unreadable: true)
            await world.assistant.hold(false)
            let runs = world.stores.effectRuns
            let noSet = await world.assistant.relayStatus() == nil
            let failures = world.stores.disk.failedSaves
            await transportPause(0.5)
            let during = world.stores.effectRuns
            world.stores.disk.makeUnreadable(.outbox, false)
            let recovered = await transportEventually { await world.assistant.recoveryCount() == recoveries + 1 }
            await transportPause(1.0)
            let later = world.stores.effectRuns
            log.check("\(code) of two requests released together, the second does not run once the save of the first one's result reported a failure (it \(name(fault))) and the files are not known: the release ends there, and neither is run from memory after the recovery",
                      sentFirst && sentSecond && one && two && runs[first] == 1 && runs[second] == nil && during[second] == nil && noSet && failures == 1
                        && recovered && later[first] == 1 && later[second] == nil,
                      "sent \(sentFirst)/\(sentSecond) held \(one)/\(two) at release \(runs) during \(during) no set \(noSet) failures \(failures) recovered \(recovered) later \(later) told \(told(phone, first)) / \(told(phone, second))")
            await world.stop()
        }
    }

    // MARK: R11, the assistant's host started again

    /// Over a file that cannot be read.
    static func linkAssistantStartUnreadable(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await uncertainWorld(log, group, "PK74") else { return }
        let phone = world.phones[0]
        var secret: LinkSecretKey?
        if case .value(let stored) = phone.store.loadKey() { secret = stored }
        await world.relaysDown()
        _ = await transportEventually {
            let up = await world.assistant.snapshot().relaysUp
            let other = await phone.simulator.snapshot().relaysUp
            return up == 0 && other == 0
        }
        let text = "posted before the assistant was started again over a file it could not read"
        await world.assistant.post(text)
        let waiting = await world.assistant.relayStatus()?.waiting ?? 0
        world.stores.disk.makeUnreadable(.pairings, true)
        await world.assistant.start(relays: world.endpoints)
        let paused = await world.assistant.snapshot().phase == .paused(.pairings)
        let noSet = await world.assistant.currentSet() == nil
        // Every entry, while the file cannot be read.
        let saves = world.stores.disk.saveCount
        let posted = await world.assistant.post("posted while the file could not be read")
        let wiped = await world.assistant.wipe()
        let code = await world.assistant.pairingCode(relays: world.addresses)
        var removed = false
        if let device = await phone.simulator.snapshot().device, let key = try? LinkPublicKey(hex: device) { removed = await world.assistant.unpair(key) }
        await world.assistant.hold(true)
        await world.assistant.hold(false)
        await world.relaysUp()
        _ = await transportEventually { await phone.simulator.snapshot().relaysUp == 2 }
        await transportPause(0.8)
        var left: [String] = []
        if let secret { left = await published(world, for: secret) }
        let open = await openConnections(world)
        let refused = !posted && !wiped && code == nil && !removed && world.stores.disk.saveCount == saves
        log.check("PK74 an assistant started again while its relay set runs, over a file it cannot read now: the set is ended before anything is read, what waited in it is not published when the relays return, and every entry is refused without a save",
                  waiting >= 1 && paused && noSet && secret != nil && !left.contains { $0.contains(text) } && open == 2 && refused,
                  "waiting \(waiting) paused \(paused) no set \(noSet) published \(left.filter { $0.contains(text) }.count) open \(open) refused \(refused)")
        world.stores.disk.makeUnreadable(.pairings, false)
        let delivered = await transportEventually { await said(phone).last == text }
        await transportPause(0.4)
        let texts = await said(phone)
        log.check("PK74b read again, the link is recovered from its files and the post they hold is delivered once",
                  delivered && texts.filter { $0 == text }.count == 1 && !texts.contains("posted while the file could not be read"), "delivered \(delivered) \(texts)")
        await world.stop()
    }

    /// Over files that can be read.
    static func linkAssistantStartReadable(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard let world = await uncertainWorld(log, group, "PK75", keep: false) else { return }
        let phone = world.phones[0]
        await world.relaysDown()
        _ = await transportEventually {
            let up = await world.assistant.snapshot().relaysUp
            let other = await phone.simulator.snapshot().relaysUp
            return up == 0 && other == 0
        }
        let text = "posted before the assistant was started again"
        await world.assistant.post(text)
        let former = await world.assistant.currentSet()
        let waiting = await former?.status().waiting ?? 0
        let made = await world.assistant.relaySetsMade()
        await world.assistant.start(relays: world.endpoints)
        let current = await world.assistant.currentSet()
        let left = await former?.status()
        let madeNow = await world.assistant.relaySetsMade()
        // One ticker: it cannot tick more often than its pause allows.
        let began = Date()
        let ticks = await world.assistant.tickCount()
        await transportPause(1.2)
        let ticked = await world.assistant.tickCount() - ticks
        let most = Int(Date().timeIntervalSince(began) / 0.040) + 2
        await world.relaysUp()
        let delivered = await transportEventually { await said(phone).last == text }
        await transportPause(0.4)
        let texts = await said(phone)
        log.check("PK75 an assistant started again while its relay set runs (everything can be read) ends that set and its ticker first: one set, what waited in the old one gone with it, one ticker; the post the files hold is delivered once",
                  waiting >= 1 && former != nil && current != nil && former !== current && left?.waiting == 0 && madeNow == made + 1
                    && ticked >= 1 && ticked <= most && delivered && texts.filter { $0 == text }.count == 1,
                  "waiting \(waiting) replaced \(former != nil && current != nil && former !== current) left \(String(describing: left?.waiting)) made \(madeNow - made) ticks \(ticked) of at most \(most) delivered \(delivered)")
        await world.stop()
    }
}
