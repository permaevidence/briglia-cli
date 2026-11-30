import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Stage S11: `host-push` (see PhoneChannelSelftest+Delivery.swift).

extension PhoneChannelSelftest {
    /// (Phone polish §2) A registration in the Worker's own shape, since the
    /// assistant pings only those: the 8-character `token` repeated to 64 hex
    /// characters, and a canonical `v1.<day>.<43 base64url>` capability.
    static func pushToken(_ token: String) -> String { String(repeating: token, count: 64 / max(token.count, 1)) }
    static func pushCapability(_ token: String) -> String { "v1.20422." + String(repeating: token, count: 5) + "BBA" }

    static func pushRegister(token: String) -> ControlMessage? {
        try? ControlMessage(.pushRegister, [
            .init("id", .string("push-" + String(token.prefix(8)))), .init("token", .string(pushToken(token))),
            .init("capability", .string(pushCapability(token))), .init("environment", .string("sandbox")),
        ])
    }

    @MainActor static func pings(_ host: FakeBlobHost) -> [String] {
        host.pings.map { String(decoding: $0, as: UTF8.self) }
    }

    static func hostPush(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await pushGuard(log)
        let endpoint = FakeBlobHost(loop: group.next())
        guard (try? await endpoint.start()) != nil, let seam = try? BlobEndpoint(loopback: endpoint.base + "/") else {
            log.check("PU1 the fake push endpoint started", false)
            return
        }
        await pushDecisions(log, group, endpoint, seam)
        await pushPresentWaits(log, group, endpoint, seam)
        // (Codex S11 round 1, R4)
        await pushDeadlineKept(log, group, endpoint, seam, partial: false)
        await pushDeadlineKept(log, group, endpoint, seam, partial: true)
        pushDeadlineQueue(log)
        await pushWithoutEndpoint(log, group)
        await pushMalformed(log, group, endpoint, seam)
        await endpoint.stop()
    }

    /// A present phone that has not acknowledged an entry yet (its store
    /// fails) gets its 5 seconds: no ping at 1 second, one at 5.
    @MainActor static func pushPresentWaits(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ endpoint: FakeBlobHost, _ seam: BlobEndpoint) async {
        let world = ChannelWorld(log, group, tick: 1_000, adjust: { $0.pushEndpoint = seam })
        guard await world.startPaired(), let register = pushRegister(token: "33ee44ff"), let key = await world.device() else {
            log.check("PU11p a phone paired", false); await world.stop(); return
        }
        let phone = world.phones[0]
        try? await phone.simulator.request(register)
        let registered = await transportEventually(10) { world.service.delivery.counts.registrations == 1 }
        let present = await transportEventually { world.service.isConnected(key) }
        phone.store.failStores(1_000)
        let before = endpoint.pings.count
        await sendInitiated(world, "PU11 not acknowledged yet")
        await lookAfter(world, 1)
        await transportPause(0.4)
        let notYet = endpoint.pings.count == before
        await lookAfter(world, 5)
        let then = await transportEventually(3) { endpoint.pings.count == before + 1 }
        log.check("PU11 a present phone with an entry it has not acknowledged (its store fails) is not pinged before its 5 seconds, and is pinged once they passed",
                  registered && present && notYet && then, "registered \(registered) present \(present) pings \(before)→\(endpoint.pings.count)")
        phone.store.failStores(0)
        await world.stop()
    }

    /// Which configuration may reach a push service at all, and the guard.
    @MainActor static func pushGuard(_ log: TransportLog) {
        let testing = PhoneLinkService.Configuration()
        let production = ConversationManager.phoneLinkProductionConfiguration()
        // (Phone polish §2) The release now has the Worker.
        log.check("PU0 a configuration made for a test or a lab has no push endpoint; production takes the release's Worker (no override in this scratch home)",
                  testing.pushEndpoint == nil && ChannelWorld.configuration().pushEndpoint == nil
                      && PhoneDelivery.productionPushEndpoint == workerAddress
                      && production.pushEndpoint?.base == workerAddress && production.pushSource == "default",
                  "\(String(describing: production.pushEndpoint?.base)) \(String(describing: production.pushSource))")
        pushPolish(log)
        let publicPush = try? BlobEndpoint(url: "https://push.briglia.example/")
        log.check("PU0b the network guard covers the ping: a public push endpoint's ping address is refused before it is even looked up; the loopback seam is not",
                  BlobHTTP.networkGuard && publicPush.map { BlobHTTP.guardRefusesLookup(PhonePush.pingEndpoint($0)) } == true
                      && (try? BlobEndpoint(loopback: "http://127.0.0.1:9/")).map { BlobHTTP.guardRefusesLookup(PhonePush.pingEndpoint($0)) } == false
                      && publicPush.map { PhonePush.pingEndpoint($0).path } == "/ping")
    }

    @MainActor static func pushDecisions(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ endpoint: FakeBlobHost, _ seam: BlobEndpoint) async {
        let world = ChannelWorld(log, group, tick: 1_000, adjust: { $0.pushEndpoint = seam })
        guard await world.startPaired(), let register = pushRegister(token: "00aa11bb") else {
            log.check("PU1 a phone paired", false)
            await world.stop()
            return
        }
        let phone = world.phones[0]
        try? await phone.simulator.request(register)
        let answered = await transportEventually(10) { phone.reports.outcomes.contains("result") }
        let saved = world.fileBytes(PhoneSideFiles.pushFileName).flatMap { try? JSONDecoder().decode(PhonePushDocument.self, from: $0) }
        log.check("PU1 `push_register` (numbered) is saved for the phone's current pairing and answered with a result ok",
                  answered && saved?.phones.count == 1 && saved?.phones.first?.token == pushToken("00aa11bb") && saved?.phones.first?.environment == "sandbox"
                      && world.service.delivery.counts.registrations == 1, "\(phone.reports.outcomes) \(String(describing: saved))")

        // Present and acknowledging: no ping.
        await sendInitiated(world, "PU2 seen at once")
        _ = await transportEventually(10) { world.shown().contains("PU2 seen at once") }
        await transportPause(0.3)
        await lookAfter(world, 6)
        log.check("PU2 a phone that is present (heard just now) and acknowledges within 5 seconds is not pinged",
                  endpoint.pings.isEmpty && world.service.delivery.counts.pings == 0, "\(pings(endpoint))")

        // Present but silent: pinged after 5 seconds without an
        // acknowledgement.
        try? await phone.simulator.presence("active")
        await transportPause(0.3)
        await phone.simulator.stop()
        await sendInitiated(world, "PU4 not acknowledged", waitForRelay: false)
        world.service.tickForTesting()
        await transportPause(0.4)
        let none = endpoint.pings.isEmpty
        await lookAfter(world, 6)
        let later = await transportEventually(5) { endpoint.pings.count == 1 }
        log.check("PU4 a present phone that has not acknowledged after 5 seconds is pinged then, not before",
                  none && later, "\(endpoint.pings.count) \(world.service.delivery.counts)")

        // In the background (and then suspended, as iOS does): pinged at
        // once, without the 5 seconds.
        world.clock.advance(seconds: 10)
        await phone.simulator.start()
        _ = await transportEventually(10) { await phone.simulator.snapshot().reconciled }
        try? await phone.simulator.presence("background")
        await transportPause(0.4)
        await phone.simulator.stop()
        await sendInitiated(world, "PU3 while in the background", waitForRelay: false)
        world.service.tickForTesting()
        let pinged = await transportEventually(3) { endpoint.pings.count == 2 }
        let body = pings(endpoint).last ?? ""
        log.check("PU3 a phone that said it went to the background is pinged at once: one POST /ping with its token, capability and environment, and nothing of the message",
                  pinged && body.contains("\"token\":\"\(pushToken("00aa11bb"))\"") && body.contains("\"capability\":\"\(pushCapability("00aa11bb"))\"") && body.contains("sandbox")
                      && !body.contains("PU3") && !body.contains("Bree"), "\(body) \(world.service.delivery.counts)")

        // A burst: one ping, at most one every 3 seconds.
        world.clock.advance(seconds: 60)
        await sendInitiated(world, "PU5 first of a burst", waitForRelay: false)
        world.service.tickForTesting()
        await sendInitiated(world, "PU5 second of a burst", waitForRelay: false)
        world.service.tickForTesting()
        await sendInitiated(world, "PU5 third of a burst", waitForRelay: false)
        world.service.tickForTesting()
        let burst = await transportEventually(5) { endpoint.pings.count == 3 }
        await transportPause(0.4)
        let one = endpoint.pings.count == 3
        await lookAfter(world, 4)
        await transportPause(0.4)
        log.check("PU5 a burst for an absent phone is one ping (the next only 3 seconds later, for what came after it): the coalescing",
                  burst && one && endpoint.pings.count <= 4 && world.service.delivery.counts.pingsCoalesced >= 1,
                  "\(endpoint.pings.count) \(world.service.delivery.counts)")

        // After a restart: what is still owed is pinged at the first look
        // (the point of plan §26 row 2: nothing is republished by itself
        // for a phone that never opens a session).
        let before = endpoint.pings.count
        await world.restart()
        await lookAfter(world, 1)
        let afterRestart = await transportEventually(5) { endpoint.pings.count == before + 1 }
        log.check("PU6 after a restart, a phone that is still owed entries is pinged once at the first look",
                  afterRestart, "\(before)→\(endpoint.pings.count)")

        // A refused ping is counted, not repeated.
        var faults = endpoint.faults
        faults.pingStatus = 403
        endpoint.faults = faults
        world.clock.advance(seconds: 60)
        await sendInitiated(world, "PU7 refused ping")
        world.service.tickForTesting()
        _ = await transportEventually(5) { world.service.delivery.lastPingOK == false }
        log.check("PU7 a ping the endpoint refuses is counted as failed (doctor shows it) and not repeated by itself",
                  world.service.delivery.counts.pingFailures == 1 && world.service.delivery.lastPingOK == false, "\(world.service.delivery.counts)")
        faults.pingStatus = nil
        endpoint.faults = faults

        // A second phone with no registration: never pinged.
        guard await world.pairPhone() else { log.check("PU8 a second phone paired", false); await world.stop(); return }
        await world.phones[1].simulator.stop()
        await transportPause(0.5)
        world.clock.advance(seconds: 60)
        let noToken = world.service.delivery.counts.pingsNoToken
        await sendInitiated(world, "PU8 two phones, one registered")
        // (6 s: whether or not a last acknowledgement of the phone was
        // still on its way when it stopped, the ping is due by then.)
        await lookAfter(world, 6)
        let counted = await transportEventually(5) {
            world.service.tickForTesting()
            return world.service.delivery.counts.pingsNoToken > noToken
        }
        let devices = world.service.snapshot().devices.map { "\($0.name) \($0.counter)/\($0.acknowledged)" }
        log.check("PU8 a phone that never registered for pushes is not pinged (counted); the registered one is",
                  counted, "\(world.service.delivery.counts) \(devices)")
        // Removal: its registration goes.
        if let device = world.service.snapshot().devices.first?.key {
            _ = world.service.unpair(device)
            world.service.tickForTesting()
        }
        let left = world.fileBytes(PhoneSideFiles.pushFileName).flatMap { try? JSONDecoder().decode(PhonePushDocument.self, from: $0) }
        log.check("PU9 a removed phone's push registration is removed with it", left?.phones.isEmpty == true, "\(String(describing: left))")
        await world.stop()
    }

    @MainActor static func pushWithoutEndpoint(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group, tick: 1_000, adjust: { _ in })
        guard await world.startPaired(), let register = pushRegister(token: "22cc33dd") else {
            log.check("PU10 a phone paired", false)
            await world.stop()
            return
        }
        try? await world.phones[0].simulator.request(register)
        _ = await transportEventually(10) { world.phones[0].reports.outcomes.contains("result") }
        await world.phones[0].simulator.stop()
        await transportPause(0.5)
        world.clock.advance(seconds: 60)
        await sendInitiated(world, "PU10 no endpoint")
        await lookAfter(world, 6)
        log.check("PU10 with no push endpoint configured (this build) a ping that is due is counted, and nothing is dialled",
                  world.service.delivery.counts.pingsNoEndpoint >= 1 && world.service.delivery.counts.pings == 0, "\(world.service.delivery.counts)")
        await world.stop()
    }
}
