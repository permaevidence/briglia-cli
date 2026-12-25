import ArgumentParser
import BrigliaLink
import Foundation
import NIOCore
import NIOPosix
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

extension PhoneChannelSelftest.ComputerPeer {
    // Bound only this process, including synchronous waits.
    private static func armDeadline(_ seconds: UInt32) throws {
        signal(SIGALRM, SIG_DFL)
        var alarms = sigset_t()
        sigemptyset(&alarms)
        sigaddset(&alarms, SIGALRM)
        guard pthread_sigmask(SIG_UNBLOCK, &alarms, nil) == 0 else { throw Failure() }
        _ = alarm(seconds)
    }

    @MainActor func run() async throws {
        let home = try Home(self)
        let log = TransportLog()
        print("— \(rawValue)")
        let checks: Int
        switch self {
        case .control:
            try await Self.controls(log, home)
            checks = Self.controlCount
        case .declineControl:
            try Self.declineControls(log)
            checks = Self.declineControlCount
        case .loopback, .decline:
            // Last resort for a wedged start, stop, disk or event loop.
            try Self.armDeadline(360)
            defer { _ = alarm(0) }
            let scratch = try Scratch(home)
            let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
            do {
                try await Self.exchange(log, group, scratch, declining: self == .decline)
            } catch {
                try? await group.shutdownGracefully()
                throw Failure()
            }
            try await group.shutdownGracefully()
            try scratch.verify()
            guard try Store.info(Scratch.leaf, in: scratch.folder) == nil else { throw Failure() }
            if self == .decline {
                log.check("LD06 service, relay and event loops stopped", true)
                checks = 6
            } else {
                log.check("LX05 service, relay and event loops stopped", true)
                checks = 5
            }
        }
        try home.verify()
        PhoneChannelSelftest.networkGuardCheck(log, rawValue)
        guard log.counts.total == checks + 1,
              PhoneChannelSelftest.summary(log) == 0 else { throw ExitCode(1) }
    }

    struct Pin: Sendable {
        let endpoint: RelayEndpoint

        init(_ port: Int) throws {
            guard (1024...65535).contains(port) else { throw Failure() }
            let text = "ws://127.0.0.1:\(port)/"
            endpoint = try RelayEndpoint(loopback: text)
            guard endpoint.text == text, endpoint.dialHost == "127.0.0.1", endpoint.dialPort == port,
                  !endpoint.usesTLS else { throw Failure() }
        }

        func resolve(_ text: String) -> RelayEndpoint? {
            LinkText.same(text, endpoint.text) ? endpoint : nil
        }

        func payload(_ text: String, main: LinkPublicKey, now: Int64) throws -> Data {
            let offer = try PairingOffer(payload: text)
            guard offer.assistant == main, offer.name == "First", offer.relays == [endpoint.text],
                  now >= 0, offer.expiresAt > now, offer.expiresAt - now <= PairingOffer.lifetimeSeconds,
                  try LinkText.same(offer.payload(), text) else { throw Failure() }
            return Data(text.utf8)
        }
    }

    @MainActor private static func exchange(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup,
                                            _ scratch: Scratch, declining: Bool) async throws {
        let clock = PhoneLinkClock()
        let relay = try FakeRelayServer(loop: group.next(), clock: clock)
        let keys = ChannelKeyBox()
        let carriers = Carriers()
        var host: PhoneLinkService?
        do {
            try scratch.verify()
            let pin = try Pin(await relay.start(port: 0))
            guard await relay.boundHost() == "127.0.0.1",
                  await relay.address() + "/" == pin.endpoint.text else { throw Failure() }
            try scratch.verify()
            var config = PhoneLinkService.Configuration()
            config.endpoint = { pin.resolve($0) }
            config.delivery.fallback = false
            // Only the relay pump drives the exercise. No periodic file
            // maintenance or session nudges during the bounded handshake.
            config.tickMilliseconds = 600_000
            guard !config.production, config.pushEndpoint == nil, config.blobHosts == [],
                  config.mainMembership == nil, config.extraMembership == nil else { throw Failure() }
            let service = PhoneLinkService(disk: PhoneLinkDisk(directory: scratch.url), keys: keys.store,
                                           loop: group.next(), clock: clock, configuration: config, carriers: carriers)
            host = service
            carriers.service = service
            carriers.pin = pin
            carriers.scratch = scratch
            service.start()
            guard service.usesFixtureCarriers, service.snapshot().pause == .noKey,
                  case .success(let text) = service.pairingOffer(relays: [pin.endpoint.text], name: "First"),
                  let key = keys.current, keys.counts.saves == 1, service.assistantKeyHexForTesting == key.publicKey.hex
            else { throw Failure() }
            carriers.main = key.publicKey
            carriers.epoch = service.snapshot().epoch
            if declining { carriers.source = DeclineSource(relay: relay, key: key, clock: clock) }
            try await wait(seconds: 15, scratch: scratch) {
                guard let status = await service.relayStatus(), status.relays.count == 1,
                      let line = status.relays.first else { return false }
                return line.up && line.caughtUp && line.address == pin.endpoint.text && service.snapshot().relaysUp == 1
            }
            guard service.snapshot().pairingOpen, service.snapshot().devices.isEmpty,
                  await relay.currentStats().open == 1 else { throw Failure() }
            let bytes = try pin.payload(text, main: key.publicKey, now: clock.now().seconds)
            try await pair(bytes, log, carriers, service, scratch)
            if declining {
                log.check("LD02 one authenticated main pairing and offer retired", true)
            } else {
                log.check("LX02 one authenticated main pairing and offer retired", true)
            }

            let answers = declining ? 6 : 4
            var refused = false
            try await wait(seconds: 60, scratch: scratch) {
                guard carriers.current(service), service.stateCountsForTesting.dropped == 0 else { throw Failure() }
                if declining {
                    if !refused, carriers.decline?.command != nil, carriers.operationLifetime?.isValid == false {
                        refused = true
                        log.check("LD03 one verified numbered create refused with a matching typed result", true)
                    }
                    return refused && carriers.decline?.complete == true && service.stateCountsForTesting.answered == 6 &&
                        service.requestsInFlightForTesting == 0 && service.liveRequestsForTesting == 0
                }
                return carriers.reads?.complete == true && service.stateCountsForTesting.answered == 4 &&
                    service.requestsInFlightForTesting == 0 && service.liveRequestsForTesting == 0
            }
            if declining {
                guard let decline = carriers.decline else { throw Failure() }
                try decline.settled(service, scratch)
                log.check("LD04 refusal acknowledged and three fresh reads answered without a change", true)
            } else {
                log.check("LX03 two distinct state reads and separate discovery probes answered", true)
            }
            // Wait for the simulator to close its own socket after the refresh.
            try await wait(seconds: 15, scratch: scratch) {
                let stats = await relay.currentStats()
                guard carriers.current(service), stats.accepted <= 2 else { throw Failure() }
                return stats.connections == 2 && stats.open == 1 && stats.left == 1
            }
            await relay.pauseListening()
            guard carriers.current(service), let reads = carriers.reads,
                  declining ? carriers.decline?.complete == true : reads.complete,
                  let status = await service.relayStatus(), status.up == 1,
                  status.counters.unwrappable == 0 else { throw Failure() }
            await service.settleBeforeExit(drainSeconds: 3)
            await relay.stop()
            try await wait(seconds: 5, scratch: scratch) {
                let stats = await relay.currentStats()
                return stats.accepted == 2 && stats.left == 2 && stats.open == 0
            }
            let events = await relay.publishedEvents()
            let stats = await relay.currentStats()
            guard stats.connections == 2, stats.publishedIDs == events.map(\.id),
                  await relay.boundHost().isEmpty else { throw Failure() }
            if declining {
                guard let decline = carriers.decline else { throw Failure() }
                try decline.audit(events, key: key, now: clock.now(), finished: true)
                try decline.settled(service, scratch)
            } else {
                try transcript(events, key: key, now: clock.now(), expected: reads)
            }
            let end = service.snapshot()
            let files = service.fileCountsForTesting
            let delivery = service.delivery.counts
            guard !carriers.failed, !end.started, end.pause == .stopped, !end.hasSet, end.exitDrained == true,
                  end.paired == 1, end.unpaired == 0, end.devices.count == 1, end.devices.first?.key == reads.phone,
                  end.waiting == 0, !end.handing, end.counted.isEmpty, end.unknownWraps == 0,
                  end.lostSends == 0, end.refusedSends == 0, service.failedLinkSavesForTesting == 0,
                  service.stateCountsForTesting.answered == answers, service.stateCountsForTesting.dropped == 0,
                  service.requestsInFlightForTesting == 0, service.liveRequestsForTesting == 0,
                  files.taken == 0, files.refused == 0, files.notFetched == 0, files.sent == 0, files.inline == 0,
                  delivery.registrations == 0, delivery.registrationsRefused == 0, delivery.pings == 0,
                  service.delivery.push?.isEmpty == true else { throw Failure() }
            if declining {
                log.check("LD05 one session, one command and only the permitted authenticated controls", true)
            } else {
                log.check("LX04 one session and only the permitted authenticated controls", true)
            }
        } catch {
            if let host, host.snapshot().started {
                if host.snapshot().pairingOpen { host.cancelPairingOffer() }
                await host.stop()
            }
            await relay.stop()
            throw Failure()
        }
    }

    @MainActor private static func pair(_ bytes: Data, _ log: TransportLog, _ carriers: Carriers,
                                        _ host: PhoneLinkService, _ scratch: Scratch) async throws {
        let fixture = try Fixture(bytes, in: scratch)
        if carriers.source != nil {
            log.check("LD01 private fixture ready", true)
        } else {
            log.check("LX01 private fixture ready", true)
        }
        do {
            try await wait(seconds: 240, scratch: scratch) {
                guard !carriers.failed, host.snapshot().pause == nil else { throw Failure() }
                if carriers.reads != nil { return carriers.current(host) }
                guard host.snapshot().pairingOpen else { throw Failure() }
                try fixture.verify()
                return false
            }
        } catch {
            try? fixture.remove()
            throw Failure()
        }
        try fixture.remove()
    }

    @MainActor private static func wait(seconds: Int, scratch: Scratch,
                                        until ready: @MainActor () async throws -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(seconds))
        while !Task.isCancelled, clock.now < deadline {
            try scratch.verify()
            if try await ready() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw Failure()
    }
}
