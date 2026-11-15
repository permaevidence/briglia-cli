import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Host groups, part 3: work that suspends and resumes into a link that is
// no longer the one it worked for; work that waits; the sign-in address;
// the process ending at each persistence point.
extension PhoneChannelSelftest {

    @MainActor
    static func hostResume(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired(), let device = await world.device() else {
            log.check("CR0 the world started", false)
            await world.stop()
            return
        }
        let phone = world.phones[0]

        // A recovery while the core holds a text.
        world.store.held = true
        _ = try? await phone.simulator.say("in the core during a recovery")
        let inCore = await transportEventually { world.store.saveCalls["in the core during a recovery"] == 1 }
        let epoch = world.service.snapshot().epoch
        world.disk.failNextSaveForTesting(of: LinkFile.outbox.rawValue, .before)
        _ = world.service.post("this save fails and the link is recovered")
        let moved = world.service.snapshot()
        // (No relay: what follows is the host's own doing, not a resend.)
        await world.relaysDown()
        world.store.release()
        let again = await transportEventually { world.service.snapshot().recoveries >= moved.recoveries + 1 }
        let clear = await transportEventually { world.service.removalGate() == .clear }
        await world.relaysUp()
        world.resendDue()
        let settled = await transportEventually { phone.reports.outcomes.count == 1 && dealt(phone.reports.outcomes.last) }
        log.check("CR1 the core returns into a link that was recovered meanwhile (the epoch moved): the host asks for a recovery instead of telling that link",
                  inCore && moved.epoch > epoch && again, "epoch \(epoch)→\(moved.epoch) recoveries \(world.service.snapshot().recoveries)")
        log.check("CR2 that recovery finds the carrier and settles the receipt with no phone in reach; the phone learns it later, and the text was processed once",
                  clear && settled && world.store.saveCalls["in the core during a recovery"] == 1 && world.store.order.count == 1,
                  "\(phone.reports.outcomes) \(world.store.saveCalls)")

        // Work that waits is dropped by a recovery, not replayed from memory.
        world.store.held = true
        _ = try? await phone.simulator.say("first kept")
        _ = try? await phone.simulator.say("second kept")
        let waiting = await transportEventually { world.store.saveCalls["first kept"] == 1 && world.service.snapshot().waiting == 1 }
        world.disk.failNextSaveForTesting(of: LinkFile.outbox.rawValue, .before)
        _ = world.service.post("another failed save")
        let dropped = world.service.snapshot().waiting == 0
        // (No relay: the phone's resend cannot be what brings it back.)
        await world.relaysDown()
        world.store.release()
        await transportPause(0.5)
        let notReplayed = world.store.saveCalls["second kept"] == nil
        await world.relaysUp()
        world.resendDue()
        let both = await transportEventually {
            world.store.order.suffix(2) == ["first kept", "second kept"] && phone.reports.outcomes.count == 3
                && phone.reports.outcomes.allSatisfy { dealt($0) }
        }
        log.check("CR3 a text that waited for the core when the link was recovered is dropped, not run from memory",
                  waiting && dropped && notReplayed, "waiting \(world.service.snapshot().waiting) \(world.store.saveCalls)")
        log.check("CR4 the receipts say what is owed: the phone's resend brings it back, and each text is stored once, in order",
                  both && world.store.saveCalls["second kept"] == 1 && world.store.saveCalls["first kept"] == 1,
                  "\(world.store.order) \(phone.reports.outcomes)")

        // A text that waits for a phone that is removed meanwhile.
        world.store.held = true
        _ = try? await phone.simulator.say("in the core at the removal")
        _ = try? await phone.simulator.say("waits at the removal")
        _ = await transportEventually { world.store.saveCalls["in the core at the removal"] == 1 && world.service.snapshot().waiting == 1 }
        let removed = world.service.unpair(device)
        let afterRemoval = world.service.snapshot()
        world.store.release()
        await transportPause(0.5)
        log.check("CR5 a phone is removed while its text waits: the waiting text is not given to the core, and the one in the core settles nothing",
                  removed == .taken && afterRemoval.waiting == 0 && afterRemoval.devices.isEmpty
                    && world.store.saveCalls["waits at the removal"] == nil && phone.reports.outcomes.count == 3,
                  "\(removed) \(world.store.saveCalls) \(phone.reports.outcomes)")
        await world.stop()
    }

    @MainActor
    static func hostSignIn(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired() else {
            log.check("CI0 the world started", false)
            await world.stop()
            return
        }
        let phone = world.phones[0]
        _ = try? await phone.simulator.say("signin:first")
        let taken = await transportEventually { phone.reports.outcomes == ["signin"] && world.shown() == ["sign-in taken"] }
        log.check("CI1 a sign-in address typed as text is an effect: run once, answered `signin`, never a carrier; its fixed reply goes to that phone as a notice",
                  taken && world.store.signInRuns["signin:first"] == 1 && world.store.order.isEmpty
                    && phone.reports.shown.first?.role == "notice", "\(phone.reports.outcomes) \(world.shown()) \(world.store.signInRuns)")

        // The begin cannot be saved: nothing runs.
        world.disk.failNextSaveForTesting(of: LinkFile.receipts.rawValue, .before, skipping: 1)
        _ = try? await phone.simulator.say("signin:begin fails")
        let recovered = await transportEventually { world.service.snapshot().recoveries >= 2 && world.service.snapshot().pause == nil }
        world.resendDue()
        let later = await transportEventually { phone.reports.outcomes.count == 2 && dealt(phone.reports.outcomes.last, "signin") }
        await transportPause(0.3)
        log.check("CI2 an effect whose begin could not be saved does not run then; after the recovery the resend runs it, and it ran once in all",
                  recovered && later && world.store.signInRuns["signin:begin fails"] == 1, "\(world.store.signInRuns) \(phone.reports.outcomes)")

        // The process ends while the effect runs.
        world.store.signInHeld = true
        _ = try? await phone.simulator.say("signin:interrupted")
        let running = await transportEventually { world.store.signInRuns["signin:interrupted"] == 1 }
        await world.restart()
        world.store.release()
        world.resendDue()
        let uncertain = await transportEventually { phone.reports.outcomes.count == 3 && dealt(phone.reports.outcomes.last, "uncertain") }
        await transportPause(0.3)
        log.check("CI3 the process ends while an effect runs: the receipt was begun, the next start settles it (`uncertain`), and it is never run again",
                  running && uncertain && world.store.signInRuns["signin:interrupted"] == 1, "\(phone.reports.outcomes) \(world.store.signInRuns)")

        // The effect returns into a recovered link.
        world.store.signInHeld = true
        _ = try? await phone.simulator.say("signin:during a recovery")
        _ = await transportEventually { world.store.signInRuns["signin:during a recovery"] == 1 }
        world.disk.failNextSaveForTesting(of: LinkFile.outbox.rawValue, .before)
        _ = world.service.post("a failed save while the sign-in runs")
        world.store.release()
        world.resendDue()
        let settled = await transportEventually { phone.reports.outcomes.count == 4 && dealt(phone.reports.outcomes.last, "uncertain") }
        await transportPause(0.4)
        log.check("CI4 an effect that returns into a recovered link is not finished from memory: settled `uncertain` by the recovery, run once, and no reply is posted from it",
                  settled && world.store.signInRuns["signin:during a recovery"] == 1 && world.shown().count == 2,
                  "\(phone.reports.outcomes) \(world.shown())")
        await world.stop()
    }

    @MainActor
    static func hostCrash(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired() else {
            log.check("CP0 the world started", false)
            await world.stop()
            return
        }
        let phone = world.phones[0]

        // After the receipt was admitted, before the carrier was saved.
        world.store.next = [.notSaved]
        world.store.held = true
        _ = try? await phone.simulator.say("ends before the carrier")
        let admitted = await transportEventually { world.store.saveCalls["ends before the carrier"] == 1 }
        // (The item's identity, read while its receipt is still a record.)
        let identity = world.firstReceipt()
        await world.service.stop()
        world.store.release()
        await world.restart()
        let lookups = world.store.lookups
        world.resendDue()
        let once = await transportEventually {
            phone.reports.outcomes.count == 1 && dealt(phone.reports.outcomes.last) && world.store.order == ["ends before the carrier"]
        }
        log.check("CP1 the process ends after the receipt was admitted and before the carrier was saved: the start looks the carrier up, finds it readably absent, and the resend is processed once",
                  admitted && lookups >= 1 && once && world.store.saveCalls["ends before the carrier"] == 2,
                  "\(world.store.saveCalls) lookups \(lookups) \(phone.reports.outcomes) \(world.store.order)")

        // After the settlement: answered from the receipt. The phone has
        // nothing pending any more, so the same item (its device, number
        // and id) is wrapped again and handed to the new process's host.
        await world.restart()
        _ = await transportEventually { await phone.simulator.snapshot().reconciled && world.service.snapshot().relaysUp > 0 }
        // (The clock is the test's: once the new session is reconciled
        // nothing is sent by itself.)
        await transportPause(0.6)
        let sentBefore = await world.published()
        var injected = false
        if let identity, let again = world.handMade(.chat("ends before the carrier"), number: identity.number, id: identity.id),
           let set = world.service.currentSetForTesting() {
            world.service.deliverForTesting(.wrap(again, relay: 0), from: set)
            injected = true
        }
        // (It reached the link: the link answered it, and the answer went
        // to the relay.)
        let answered = await transportEventually { await world.published() > sentBefore }
        await transportPause(0.3)
        log.check("CP2 after the settlement and a restart the same item, handed to the host again, is answered from its receipt and not processed again",
                  injected && answered && world.store.saveCalls["ends before the carrier"] == 2 && world.store.order.count == 1,
                  "injected \(injected) answered \(answered) \(world.store.saveCalls)")

        // Outgoing: written, and the process ends before a relay had it.
        await world.relaysDown()
        let written = world.service.post("written, then the process ends")
        await world.restart()
        await world.relaysUp()
        let delivered = await transportEventually { world.shown() == ["written, then the process ends"] }
        await transportPause(0.4)
        log.check("CP3 an entry written before the process ended is delivered by the next process, once, with its number",
                  written == .taken && delivered && world.shown().count == 1 && phone.reports.shown.first?.number == 1, "\(world.shown())")

        // The gate before recovery and with nothing unsettled.
        log.check("CP4 with every receipt settled the removal gate is clear", world.service.removalGate() == .clear)
        await world.stop()
    }
}
