import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Stage S11: `host-presence`. A phone counts as present only from a live
// delivery: a wrap a relay delivered after its end-of-stored-events marker
// (`EOSE`) on that connection. The relays' stored events served again
// after a restart or a reconnection (backlog) are taken as before but say
// nothing about whether the phone is there now (S10 finding, 2026-11-26:
// a phone gone for ten minutes counted as present after a restart).

extension PhoneChannelSelftest {
    @MainActor
    static func hostPresence(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await presenceAfterRestart(log, group)
        await presenceWithoutMarker(log, group)
        await presencePing(log, group)
    }

    /// The computer's link ends; the phone sends a text the relays keep;
    /// the phone goes; ten minutes later the link starts again over the
    /// same files. Every relay has served its backlog (its marker came).
    @MainActor
    /// The two waits after the restart use the suite's default deadline
    /// (30 s): on a loaded runner (macOS CI image 20261123, 0.2.73) the
    /// backlog save took longer than the former 10 s. `detail` says what
    /// happened (published, saves, time from the restart).
    ///
    /// The phone is stopped only once a relay took the text's own wrap
    /// (`relayTook`). The former wait, "any new publish reached a relay",
    /// was met by another publish of the phone (its delayed deletion
    /// request, another of its wraps) or by the text's wrap read but not yet
    /// accepted; the phone was then stopped with the text still waiting in
    /// its relay set, which drops it, and after the restart nothing stored
    /// was there to take (0.2.74 public CI, macOS: "published true saves 0
    /// taken after 30 s", LV4 then LV1). A real phone keeps the text in its
    /// file and sends it again at its next start (LV2's return).
    private static func goneThenRestart(_ world: ChannelWorld, _ text: String) async -> (published: Bool, taken: Bool, caughtUp: Bool, detail: String) {
        let phone = world.phones[0]
        await world.service.stop()
        _ = try? await phone.simulator.say(text)
        let published = await transportEventually { await world.relayTook(text, from: phone) }
        await phone.simulator.stop()
        world.clock.advance(seconds: 600)
        await world.restart()
        let restarted = Date()
        let taken = await transportEventually { world.store.saveCalls[text] == 1 }
        let takenMs = Int(Date().timeIntervalSince(restarted) * 1000)
        let caughtUp = await transportEventually {
            guard let status = await world.service.relayStatus(), !status.relays.isEmpty else { return false }
            return status.relays.allSatisfy { $0.up && $0.caughtUp }
        }
        let caughtUpMs = Int(Date().timeIntervalSince(restarted) * 1000)
        return (published, taken, caughtUp,
                "published \(published) saves \(world.store.saveCalls[text] ?? 0) taken after \(takenMs) ms caughtUp after \(caughtUpMs) ms")
    }

    @MainActor
    private static func presenceAfterRestart(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired(), let key = await world.device() else {
            log.check("LV0p a phone paired", false); await world.stop(); return
        }
        let phone = world.phones[0]
        let liveBefore = await transportEventually { world.service.isConnected(key) }
        log.check("LV5 a phone that pairs and speaks while the link listens (its frames come after the relay's end-of-stored marker) is present and heard",
                  liveBefore && world.service.snapshot().heard[key.hex] != nil, "present \(liveBefore) heard \(String(describing: world.service.snapshot().heard[key.hex]))")
        let gone = await goneThenRestart(world, "LV1 sent while the computer was off")
        let present = world.service.isConnected(key)
        let heard = world.service.snapshot().heard[key.hex]
        log.check("LV1 after a restart the relays serve the phone's stored wraps again (a text it sent while the computer was off is taken), but the phone, gone for ten minutes, is not present: what a relay served before its end-of-stored marker is backlog and does not count as heard",
                  liveBefore && gone.published && gone.taken && gone.caughtUp && !present && heard == nil,
                  "live \(liveBefore) published \(gone.published) taken \(gone.taken) caughtUp \(gone.caughtUp) present \(present) heard \(String(describing: heard)) (\(gone.detail))")

        // The phone comes back: its frames now arrive after the marker.
        let quietUntil = world.clock.now().seconds
        await phone.simulator.start()
        let back = await transportEventually(10) { world.service.isConnected(key) }
        let at = world.service.snapshot().heard[key.hex]
        log.check("LV2 the phone comes back: its first frame after the relay's end-of-stored marker makes it present (heard at that moment, not before)",
                  back && (at ?? 0) >= quietUntil, "back \(back) heard \(String(describing: at)) quiet until \(quietUntil)")
        await world.stop()
    }

    /// A relay that never sends its marker never makes a phone present;
    /// what it delivers is still taken.
    @MainActor
    private static func presenceWithoutMarker(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        await world.startRelays()
        guard let server = world.servers.first else { await world.stop(); return }
        await server.setFaults { $0.withholdEndOfStored = true }
        world.service.start()
        guard await world.pairPhone(), let key = await world.device() else {
            log.check("LV0q a phone paired through a relay that never says it served everything stored", false); await world.stop(); return
        }
        _ = try? await world.phones[0].simulator.say("LV3 through a relay without the marker")
        let taken = await transportEventually(10) { world.store.saveCalls["LV3 through a relay without the marker"] == 1 }
        await transportPause(0.5)
        let status = await world.service.relayStatus()
        let neverCaughtUp = status.map { !$0.relays.isEmpty && $0.relays.allSatisfy { !$0.caughtUp } } ?? false
        log.check("LV3 a relay that never sends its end-of-stored marker never makes a phone present (the safe side: the phone is shown as not connected and pinged as an absent phone); what it delivers, its acknowledgements included, is still taken",
                  taken && neverCaughtUp && !world.service.isConnected(key) && world.service.snapshot().heard[key.hex] == nil,
                  "taken \(taken) neverCaughtUp \(neverCaughtUp) present \(world.service.isConnected(key)) heard \(String(describing: world.service.snapshot().heard[key.hex]))")
        await world.stop()
    }

    /// S11's wake ping: after a restart a gone phone that is owed an entry
    /// is pinged at the first look, not after the 5-second acknowledgement
    /// window a present phone gets.
    @MainActor
    private static func presencePing(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let endpoint = FakeBlobHost(loop: group.next())
        guard (try? await endpoint.start()) != nil, let seam = try? BlobEndpoint(loopback: endpoint.base + "/") else {
            log.check("SETUP-LV4 the fake push endpoint started", false)
            return
        }
        let world = ChannelWorld(log, group, tick: 1_000, adjust: { $0.pushEndpoint = seam })
        guard await world.startPaired(), let register = pushRegister(token: "11cc22dd") else {
            log.check("LV0r a phone paired", false); await world.stop(); await endpoint.stop(); return
        }
        try? await world.phones[0].simulator.request(register)
        let registered = await transportEventually(10) { world.service.delivery.counts.registrations == 1 }
        let gone = await goneThenRestart(world, "LV4 sent while the computer was off")
        let before = endpoint.pings.count
        await sendInitiated(world, "LV4 for a phone that is gone", waitForRelay: false)
        await lookAfter(world, 1)
        let pinged = await transportEventually(3) { endpoint.pings.count == before + 1 }
        log.check("LV4 after a restart, a phone that is gone (only its backlog was served) is pinged at the first look for a new entry: it is not taken for present, so it does not wait the 5 seconds a present phone gets",
                  registered && gone.taken && gone.caughtUp && pinged,
                  "registered \(registered) taken \(gone.taken) caughtUp \(gone.caughtUp) pings \(before)→\(endpoint.pings.count) \(world.service.delivery.counts) (\(gone.detail))")
        await world.stop()
        await endpoint.stop()
    }
}
