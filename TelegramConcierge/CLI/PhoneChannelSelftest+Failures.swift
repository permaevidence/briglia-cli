import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Host groups, part 2: one save that reports a failure, composed with what
// the host was doing. Taken, refused and not known are three outcomes.
extension PhoneChannelSelftest {

    private static let outbox = LinkFile.outbox.rawValue
    private static let pairings = LinkFile.pairings.rawValue
    private static let receipts = LinkFile.receipts.rawValue

    @MainActor
    static func hostSendFailures(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired() else {
            log.check("CF0 the world started", false)
            await world.stop()
            return
        }
        let phone = world.phones[0]

        world.disk.failNextSaveForTesting(of: outbox, .before)
        let refused = world.service.post("never written")
        let recovered = world.service.snapshot()
        log.check("CF1 a send whose save failed before the file changed is refused (`storage`), after the files were read back",
                  refused == .refused(.storage) && recovered.pause == nil && recovered.recoveries == 2, "\(refused) \(recovered.recoveries)")

        world.disk.failNextSaveForTesting(of: outbox, .after)
        let taken = world.service.post("written although the save reported a failure")
        let once = await transportEventually { world.shown() == ["written although the save reported a failure"] }
        log.check("CF2 a send whose save failed after it replaced the file is taken: read back from the counters, delivered once",
                  taken == .taken && once, "\(taken) \(world.shown())")

        // Not known: the save failed and the file cannot be read back.
        world.disk.failNextSaveForTesting(of: outbox, .after, thenUnreadable: true)
        let unknown = world.service.post("written, then unreadable")
        let dark = world.service.snapshot()
        let saves = world.disk.activity.saves
        let further = world.service.post("asked while not known")
        var kept = true
        do { try await world.service.sendText(chatId: PhoneLinkService.chatId, text: "sent through the channel while not known") } catch {
            kept = false
        }
        kept = kept && world.service.snapshot().heldSends == 1
        log.check("CF3 a send whose save failed and whose file cannot be read back is `unknown`: not a refusal, no relay set, and it is kept",
                  unknown == .unknown && dark.undetermined && !dark.hasSet && dark.pause == .file(.outbox), "\(unknown) \(dark.pause as Any)")
        log.check("CF4 while the files are not known a further send is refused before it writes; the channel does not throw for it: the host keeps the text",
                  further == .refused(.filesNotKnown) && kept && world.disk.activity.saves == saves, "\(further) \(kept)")
        _ = try? await phone.simulator.say("typed while the files were not known")
        await transportPause(0.4)
        let untouched = world.store.saveCalls["typed while the files were not known"] == nil
        world.disk.setUnreadableForTesting(outbox, false)
        let decided = await transportEventually {
            world.shown() == ["written although the save reported a failure", "written, then unreadable", "sent through the channel while not known"]
                && !world.service.snapshot().undetermined && world.service.snapshot().heldSends == 0
        }
        await transportPause(0.4)
        log.check("CF5 readable again: the unknown send is found written and is not sent a second time; the kept text is posted after it, once",
                  decided && world.shown().count == 3, "\(world.shown())")
        world.resendDue()
        let consumed = await transportEventually { world.store.order == ["typed while the files were not known"] }
        log.check("CF6 nothing a phone published was consumed while the files were not known; afterwards it is accepted once",
                  untouched && consumed && world.store.saveCalls["typed while the files were not known"] == 1, "\(world.store.saveCalls)")

        world.disk.failNextSaveForTesting(of: outbox, .before, thenUnreadable: true)
        let lost = world.service.post("not written, then unreadable")
        let pending = world.service.snapshot().undetermined
        world.disk.setUnreadableForTesting(outbox, false)
        let posted = await transportEventually { world.shown().last == "not written, then unreadable" }
        await transportPause(0.4)
        log.check("CF7 an unknown send that turns out not to be written is posted when the files are read again, once",
                  lost == .unknown && pending && posted && world.shown().filter { $0 == "not written, then unreadable" }.count == 1
                    && world.service.snapshot().lostSends == 0, "\(lost) \(world.shown())")

        // The entry is committed; the counters after it are not.
        let numbersBefore = phone.reports.shown.map(\.number)
        world.disk.failNextSaveForTesting(of: pairings, .before)
        let committed = world.service.post("counters not saved")
        let paused = world.service.snapshot()
        let arrived = await transportEventually { world.shown().last == "counters not saved" }
        let next = world.service.post("the next one")
        let followed = await transportEventually { world.shown().last == "the next one" }
        let numbers = phone.reports.shown.map(\.number)
        log.check("CF8 an entry whose counters could not be saved is taken (its file is the commit) and the transport ends at once; recovered, the next entry gets the next number",
                  committed == .taken && paused.pause == .failedSave && !paused.hasSet && arrived && next == .taken && followed && numbers == Array(1...Int64(numbersBefore.count + 2)),
                  "\(committed) \(numbers)")
        await world.stop()
    }

    @MainActor
    static func hostLifecycleFailures(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        // Unpairing.
        do {
            let world = ChannelWorld(log, group)
            guard await world.startPaired(), let device = await world.device() else {
                log.check("CF9 the world started", false)
                await world.stop()
                return
            }
            world.disk.failNextSaveForTesting(of: pairings, .before)
            let refused = world.service.unpair(device)
            let still = world.service.post("still paired")
            let delivered = await transportEventually { world.shown() == ["still paired"] }
            log.check("CF10 an unpairing whose save failed before the file changed is refused; the phone is still paired and reachable",
                      refused == .refused(.storage) && world.service.snapshot().devices.count == 1 && still == .taken && delivered, "\(refused)")

            await world.relaysDown()
            _ = world.service.post("waits for a relay")
            world.disk.failNextSaveForTesting(of: pairings, .after)
            let taken = world.service.unpair(device)
            let gone = world.service.snapshot()
            await world.relaysUp()
            await transportPause(1.0)
            log.check("CF11 an unpairing whose save failed after it replaced the file is taken: no device, and what waited for the phone is on no relay",
                      taken == .taken && gone.devices.isEmpty && world.shown() == ["still paired"], "\(taken) \(world.shown())")
            // The ordinary removal: what waited for the phone is withdrawn.
            let second = await world.pairPhone()
            let other = await world.device(1)
            await world.relaysDown()
            _ = world.service.post("waits for the second phone")
            let cancelledBefore = await world.service.relayStatus()?.counters.ticketsCancelled ?? -1
            let removed = other.map { world.service.unpair($0) }
            // (Asked of the relay set itself: the phone, removed, would
            // show nothing either way.)
            let cancelled = await world.service.relayStatus()?.counters.ticketsCancelled ?? -1
            await world.relaysUp()
            await transportPause(1.0)
            log.check("CF16 a phone is removed while a text for it waits for a relay: the waiting publish is withdrawn from the relay set, before the farewell",
                      second && removed == .taken && cancelledBefore == 0 && cancelled >= 1 && world.shown(1).isEmpty
                        && world.service.snapshot().devices.isEmpty,
                      "\(String(describing: removed)) cancelled \(cancelledBefore)→\(cancelled) \(world.shown(1))")
            let unknownDevice = world.service.unpair(device)
            log.check("CF12 the link's own refusal is said as such, without a recovery", unknownDevice == .refused(.link(.unknownDevice))
                        && world.service.snapshot().recoveries == gone.recoveries, "\(unknownDevice)")
            await world.stop()
        }
        // Not known, and the wipe.
        do {
            let world = ChannelWorld(log, group)
            guard await world.startPaired(), let device = await world.device() else {
                log.check("CF13 the world started", false)
                await world.stop()
                return
            }
            world.disk.failNextSaveForTesting(of: pairings, .after, thenUnreadable: true)
            let unknown = world.service.unpair(device)
            let dark = world.service.snapshot()
            log.check("CF13 an unpairing whose save failed and whose file cannot be read back is `unknown`; the relay set is gone",
                      unknown == .unknown && !dark.hasSet && dark.pause == .file(.pairings), "\(unknown) \(dark.pause as Any)")
            world.disk.setUnreadableForTesting(pairings, false)
            let read = await transportEventually { world.service.snapshot().pause == nil }
            log.check("CF14 read again, the file says it: the phone is removed", read && world.service.snapshot().devices.isEmpty)
            await world.stop()
        }
        do {
            let world = ChannelWorld(log, group)
            guard await world.startPaired() else {
                log.check("CF15 the world started", false)
                await world.stop()
                return
            }
            let generation = world.service.snapshot().wipeGeneration
            world.disk.failNextSaveForTesting(of: pairings, .before)
            let refused = world.service.wipe()
            let unchanged = world.service.snapshot().wipeGeneration
            world.disk.failNextSaveForTesting(of: pairings, .after)
            let taken = world.service.wipe()
            let raised = world.service.snapshot().wipeGeneration
            world.disk.failNextSaveForTesting(of: pairings, .after, thenUnreadable: true)
            let unknown = world.service.wipe()
            world.disk.setUnreadableForTesting(pairings, false)
            let read = await transportEventually { world.service.snapshot().pause == nil }
            log.check("CF15 a wipe: refused when the file is unchanged, taken when it was replaced, `unknown` when it cannot be read back (it then took effect: the file says so)",
                      refused == .refused(.storage) && unchanged == generation && taken == .taken && raised == generation + 1
                        && unknown == .unknown && read && world.service.snapshot().wipeGeneration == generation + 2,
                      "\(refused) \(taken) \(unknown) \(world.service.snapshot().wipeGeneration)")
            await world.stop()
        }
    }

    @MainActor
    static func hostUncertain(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired() else {
            log.check("CU0 the world started", false)
            await world.stop()
            return
        }
        let phone = world.phones[0]

        // The carrier is saved; the settlement's save fails.
        world.disk.failNextSaveForTesting(of: receipts, .before, skipping: 1)
        _ = try? await phone.simulator.say("settlement fails")
        let stored = await transportEventually { world.store.order == ["settlement fails"] }
        let recovered = await transportEventually { world.service.snapshot().recoveries >= 2 && world.service.snapshot().pause == nil }
        world.resendDue()
        let answered = await transportEventually { phone.reports.outcomes.count == 1 && dealt(phone.reports.outcomes.last) }
        log.check("CU1 the carrier is saved and the receipt's settlement fails: the host recovers from the files, finds the carrier, and the phone learns it was accepted",
                  stored && recovered && answered, "\(phone.reports.outcomes)")
        log.check("CU2 the text was given to the core once: a failed settlement is never a second processing",
                  world.store.saveCalls["settlement fails"] == 1 && world.store.order.count == 1, "\(world.store.saveCalls)")

        // The carrier's save failed and nothing was stored.
        world.store.next = [.notSaved]
        _ = try? await phone.simulator.say("not saved at first")
        let transient = await transportEventually { phone.reports.outcomes.count == 2 && phone.reports.outcomes.last == "not_saved" }
        let nothing = world.store.order.count == 1
        world.resendDue()
        let later = await transportEventually { phone.reports.outcomes.count == 3 && phone.reports.outcomes.last == "message" }
        log.check("CU3 a carrier that is verifiably not saved: `not_saved`, nothing stored; the resend is processed, once",
                  transient && nothing && later && world.store.order == ["settlement fails", "not saved at first"]
                    && world.store.saveCalls["not saved at first"] == 2, "\(phone.reports.outcomes) \(world.store.saveCalls)")

        // The carrier's save is uncertain: never retried blind.
        world.store.next = [.uncertain]
        _ = try? await phone.simulator.say("uncertain copy dropped")
        let unresolved = await transportEventually { phone.reports.outcomes.last == "unresolved" }
        world.resendDue()
        await transportPause(0.5)
        let stillOnce = world.store.saveCalls["uncertain copy dropped"] == 1
        var gate = 0
        if case .blocked(let ids) = world.service.removalGate() { gate = ids.count }
        log.check("CU4 an uncertain save: `unresolved`; a resend is a lookup that infers nothing, and the text is not given to the core again",
                  unresolved && stillOnce && gate == 1, "\(phone.reports.outcomes) calls \(world.store.saveCalls)")
        world.store.resolveCopies(loaded: false)
        world.resendDue(16)
        let processed = await transportEventually { phone.reports.outcomes.last == "message" && world.store.order.last == "uncertain copy dropped" }
        log.check("CU5 once the copy is readably gone the resend is processed, once",
                  processed && world.store.saveCalls["uncertain copy dropped"] == 2, "\(world.store.saveCalls)")

        world.store.next = [.uncertain]
        _ = try? await phone.simulator.say("uncertain copy loaded")
        let again = await transportEventually { phone.reports.outcomes.last == "unresolved" }
        world.store.resolveCopies(loaded: true)
        world.resendDue()
        let found = await transportEventually { phone.reports.outcomes.last == "message" }
        log.check("CU6 once a restart loaded the copy the resend is settled from the lookup and the text is not processed again",
                  again && found && world.store.saveCalls["uncertain copy loaded"] == 1 && world.service.removalGate() == .clear,
                  "\(world.store.saveCalls)")

        // A store that cannot be read is never read as absent.
        world.store.next = [.uncertain]
        _ = try? await phone.simulator.say("stores unreadable")
        _ = await transportEventually { phone.reports.outcomes.last == "unresolved" }
        world.store.resolveCopies(loaded: false)
        world.store.lookupUnreadable = true
        await world.restart()
        world.resendDue()
        await transportPause(0.6)
        let held = world.store.saveCalls["stores unreadable"] == 1
        world.store.lookupUnreadable = false
        world.resendDue(16)
        let then = await transportEventually { world.store.order.last == "stores unreadable" }
        log.check("CU7 across a restart with stores that cannot be read: nothing is inferred and nothing runs; readable and absent, the resend is processed once",
                  held && then && world.store.saveCalls["stores unreadable"] == 2, "\(world.store.saveCalls)")
        await world.stop()
    }
}
