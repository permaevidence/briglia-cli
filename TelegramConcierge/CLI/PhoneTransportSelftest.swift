import ArgumentParser
import BrigliaLink
import Foundation
import NIOCore
import NIOPosix
import NIOSSL

/// Stage S4 of the phone channel (plan §14.1): the relay transport over
/// real sockets. Everything runs on the loopback interface, in this
/// process and (group `sim`) in child processes of this binary: fake relay
/// servers, an assistant's end, simulated phones. **No check dials
/// anything but 127.0.0.1.**
///
/// Groups: `endpoint` (which addresses may be dialled, and how), `frames`
/// (what a line writes by itself, on an in-memory channel: no socket),
/// `socket` (one connection: upgrade, keep-alive, limits, reconnection), `tls`
/// (certificate and host-name verification against a loopback TLS
/// server), `publish` (the relay set: publishes until a relay accepted
/// them, as new wraps), `flow` (a slow consumer, a relay that does not
/// read), `link` (both ends of the link through the relays, with losses,
/// restarts, unpairing, a wipe), `sim` (`briglia __phone-sim` and
/// `__phone-relay` as processes).
///
/// It writes only to temporary directories it makes for the `sim` group
/// and joins no assistant (exempt from member entry).
struct PhoneTransportSelftest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__phone-transport-selftest",
        abstract: "Internal: verify the phone channel's relay transport over loopback sockets.",
        shouldDisplay: false
    )

    static let groups = ["endpoint", "frames", "socket", "tls", "publish", "flow", "link", "sim"]

    @Option(name: .long, help: .hidden) var only: String?
    @Option(name: .long, help: .hidden) var stopAfter: String?

    func run() async throws {
        let wanted = only.map { $0.split(separator: ",").map(String.init) } ?? PhoneTransportSelftest.groups
        // (Stage S10) No blob request of this process leaves loopback.
        BlobHTTP.networkGuard = true
        let log = TransportLog()
        log.stopAfter = stopAfter
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        for name in wanted {
            print("— \(name)")
            switch name {
            case "endpoint": PhoneTransportSelftest.endpointChecks(log)
            // No socket at all: the line's frame handler on an in-memory channel.
            case "frames":
                PhoneTransportSelftest.framesChecks(log)
                PhoneTransportSelftest.framesEnded(log)
                await PhoneTransportSelftest.inboxChecks(log)
            case "socket":
                await PhoneTransportSelftest.socketChecks(log, group)
                await PhoneTransportSelftest.socketControl(log, group)
            case "socket-control": await PhoneTransportSelftest.socketControl(log, group)
            case "tls": await PhoneTransportSelftest.tlsChecks(log, group)
            case "publish":
                await PhoneTransportSelftest.publishChecks(log, group)
                await PhoneTransportSelftest.publishLiveness(log, group)
                await PhoneTransportSelftest.publishWithdrawal(log, group)
                await PhoneTransportSelftest.publishOrdering(log, group)
                await PhoneTransportSelftest.publishPending(log, group)
                await PhoneTransportSelftest.publishShutdown(log, group)
            case "publish-liveness": await PhoneTransportSelftest.publishLiveness(log, group)
            case "publish-withdrawal": await PhoneTransportSelftest.publishWithdrawal(log, group)
            case "publish-ordering": await PhoneTransportSelftest.publishOrdering(log, group)
            case "publish-pending": await PhoneTransportSelftest.publishPending(log, group)
            case "publish-shutdown": await PhoneTransportSelftest.publishShutdown(log, group)
            case "flow": await PhoneTransportSelftest.flowChecks(log, group)
            case "link": await PhoneTransportSelftest.linkChecks(log, group)
            // The parts of `link`, one at a time (for the deliberate breaks).
            case "link-exchange": await PhoneTransportSelftest.linkExchange(log, group)
            case "link-outages": await PhoneTransportSelftest.linkOutages(log, group)
            case "link-parts": await PhoneTransportSelftest.linkParts(log, group)
            case "link-persisted-restart": await PhoneTransportSelftest.linkPersistedRestart(log, group)
            case "link-retry-clock": PhoneTransportSelftest.linkRetryClock(log)
            case "link-pair-grace": PhoneTransportSelftest.linkPairGrace(log)
            case "link-lifecycle": await PhoneTransportSelftest.linkLifecycle(log, group)
            case "link-failures": await PhoneTransportSelftest.linkFailures(log, group)
            case "link-cleanup": await PhoneTransportSelftest.linkCleanup(log, group)
            case "link-forget": await PhoneTransportSelftest.linkForgetFailures(log, group)
            case "link-recovery": await PhoneTransportSelftest.linkRecovery(log, group)
            case "link-auth": await PhoneTransportSelftest.linkAuth(log, group)
            case "link-uncertain":
                await PhoneTransportSelftest.linkUncertainForget(log, group)
                await PhoneTransportSelftest.linkUncertainAuth(log, group)
            case "link-outcomes": await PhoneTransportSelftest.linkOutcomes(log, group)
            case "link-siblings":
                await PhoneTransportSelftest.linkSiblingWrap(log, group)
                await PhoneTransportSelftest.linkSiblingEntries(log, group)
                await PhoneTransportSelftest.linkSiblingPairing(log, group)
                await PhoneTransportSelftest.linkSiblingUnanswered(log, group)
                await PhoneTransportSelftest.linkSiblingErase(log, group)
                await PhoneTransportSelftest.linkSiblingRestart(log, group)
                await PhoneTransportSelftest.linkSiblingUpkeep(log, group)
            case "link-assistant": await PhoneTransportSelftest.linkAssistantUncertain(log, group)
            case "link-entries": await PhoneTransportSelftest.linkEntries(log, group)
            case "link-assistant-entries": await PhoneTransportSelftest.linkAssistantEntries(log, group)
            case "sim": await PhoneTransportSelftest.simChecks(log, group)
            default: log.check("PT0 unknown group \(name)", false)
            }
        }
        try? await group.shutdownGracefully()
        let counts = log.counts
        if counts.failed > 0 {
            print("\n\(counts.failed) of \(counts.total) phone transport check(s) FAILED")
            throw ExitCode(1)
        }
        print("\nAll \(counts.total) phone transport checks passed")
    }

    // MARK: endpoint

    static func endpointChecks(_ log: TransportLog) {
        func refusal(_ make: () throws -> RelayEndpoint) -> RelayEndpoint.Refusal? {
            do {
                _ = try make()
                return nil
            } catch let refusal as RelayEndpoint.Refusal {
                return refusal
            } catch {
                return nil
            }
        }
        let production = try? RelayEndpoint(address: "wss://Relay.Example.com/inbox?x=1")
        log.check("PE1 production: wss, the address's own host and port, the system trust store",
                  production?.trust == .system && production?.dialHost == "relay.example.com" && production?.dialPort == 443
                    && production?.serverName == "relay.example.com" && production?.address.resource == "/inbox?x=1"
                    && production?.text == "wss://relay.example.com:443/inbox?x=1", "\(String(describing: production))")
        log.check("PE2 production refuses ws://, also to loopback",
                  refusal { try RelayEndpoint(address: "ws://relay.example.com") } == .plaintext
                    && refusal { try RelayEndpoint(address: "ws://127.0.0.1:7001") } == .plaintext
                    && refusal { try RelayEndpoint(address: "ws://localhost:7001") } == .plaintext)
        let odd = ["", "relay.example.com", "http://relay.example.com", "https://relay.example.com", "wss://", "wss://[::1]:443",
                   "wss://user@relay.example.com", "wss://relay.example.com:0", "wss://relay.example.com:65536", "wss://relay.example.com:x",
                   "wss://relay.example.com/#f", "wss://-relay.example.com", "wss://relay..example.com", "wss://relay.example.com/a b"]
        log.check("PE3 what is not a relay address is refused, by both initializers",
                  odd.allSatisfy { text in refusal { try RelayEndpoint(address: text) } == .notAnAddress }
                    && odd.allSatisfy { text in refusal { try RelayEndpoint(loopback: text) } == .notAnAddress })
        let loopback = try? RelayEndpoint(loopback: "ws://127.0.0.1:7001")
        let named = try? RelayEndpoint(loopback: "ws://LOCALHOST:7002/x")
        var plaintext = false
        if let loopback {
            do { plaintext = try loopback.tlsConfiguration() == nil } catch {}
        }
        log.check("PE4 the loopback seam: ws:// to 127.0.0.1 or localhost, dialled as 127.0.0.1, no TLS",
                  loopback?.trust == RelayEndpoint.Trust.none && loopback?.dialHost == "127.0.0.1" && loopback?.dialPort == 7001
                    && named?.dialHost == "127.0.0.1" && named?.dialPort == 7002 && named?.usesTLS == false
                    && plaintext)
        let elsewhere = ["ws://192.168.77.2:7001", "ws://relay.example.com", "ws://127.0.0.1.example.com", "ws://127.0.0.2", "ws://0.0.0.0",
                         "ws://localhost.example.com", "ws://10.0.0.1"]
        log.check("PE5 the loopback seam refuses every other host, and wss://",
                  elsewhere.allSatisfy { text in refusal { try RelayEndpoint(loopback: text) } == .notLoopback }
                    && refusal { try RelayEndpoint(loopback: "wss://127.0.0.1:7001") } == .notPlaintext)
        let configuration = try? production?.tlsConfiguration()
        var systemRoots = false
        if case .default? = configuration?.trustRoots { systemRoots = true }
        log.check("PE6 production TLS: full verification (chain and host name), the system trust store, TLS 1.2 or later, nothing added",
                  configuration?.certificateVerification == .fullVerification && systemRoots
                    && configuration?.minimumTLSVersion == .tlsv12 && configuration?.additionalTrustRoots.isEmpty == true)
        let seam = try? RelayEndpoint(testing: "wss://relay.briglia.test", dialPort: 7003, roots: Array(PhoneTransportTLSFixtures.authority.utf8))
        let seamConfiguration = try? seam?.tlsConfiguration()
        var ownRoots = false
        if case .certificates(let roots)? = seamConfiguration?.trustRoots { ownRoots = roots.count == 1 }
        log.check("PE7 the TLS test seam: still full verification of the address's name; only the authorities and the dialled socket differ",
                  seamConfiguration?.certificateVerification == .fullVerification && ownRoots && seam?.dialHost == "127.0.0.1"
                    && seam?.dialPort == 7003 && seam?.serverName == "relay.briglia.test"
                    && refusal { try RelayEndpoint(testing: "ws://relay.briglia.test", dialPort: 1, roots: nil) } == .plaintext)
        log.check("PE8 the verified name: the host; none for an IPv4 address (the connected address is checked instead)",
                  (try? RelayEndpoint(address: "wss://203.0.113.7:8443"))?.serverName == nil
                    && (try? RelayEndpoint(address: "wss://relay7.example.com"))?.serverName == "relay7.example.com"
                    && (try? RelayEndpoint(address: "wss://203.0.113.example.com"))?.serverName == "203.0.113.example.com")
        var timing = RelayTiming()
        timing.backoffBase = .seconds(1)
        timing.backoffCap = .seconds(300)
        var steps = true
        for failures in 1...40 {
            let low = timing.backoff(failures: failures, jitter: 0).nanoseconds
            let high = timing.backoff(failures: failures, jitter: 1).nanoseconds
            let whole = min(Int64(300_000_000_000), failures > 20 ? Int64(300_000_000_000) : Int64(1_000_000_000) << Int64(failures - 1))
            if high != whole || low != whole / 2 || low <= 0 || high > 300_000_000_000 { steps = false }
        }
        log.check("PE9 backoff: 1 s doubled per failure in a row, capped at 5 min, between half and the whole of each step", steps
                    && timing.backoff(failures: 0, jitter: 1) == .seconds(1) && timing.backoff(failures: 5, jitter: 7) == .seconds(16)
                    && timing.backoff(failures: 9, jitter: 1) == .seconds(256) && timing.backoff(failures: 10, jitter: 1) == .seconds(300)
                    && timing.backoff(failures: 1_000_000, jitter: 1) == .seconds(300))
        // (PHONE_MENU_DEFAULT_ON_PLAN §3.1) The environment forces with
        // exactly "1" (on) or "0" (off); anything else leaves the setting.
        // The lab overrides need the explicit "1".
        log.check("PE10 the environment's switch is exactly BRIGLIA_EXPERIMENTAL_PHONE=1 (force on) or =0 (force off); anything else leaves the setting; the lab force-on is exactly =1",
                  PhoneExperiment.isEnabled(["BRIGLIA_EXPERIMENTAL_PHONE": "1"]) && !PhoneExperiment.isEnabled(["BRIGLIA_EXPERIMENTAL_PHONE": "0"])
                    && PhoneAppSwitch.forced([:]) == nil && PhoneAppSwitch.forced(["BRIGLIA_EXPERIMENTAL_PHONE": "true"]) == nil
                    && PhoneAppSwitch.forced(["BRIGLIA_EXPERIMENTAL_PROFILES": "1"]) == nil
                    && PhoneExperiment.forcedOn(["BRIGLIA_EXPERIMENTAL_PHONE": "1"]) && !PhoneExperiment.forcedOn([:])
                    && !PhoneExperiment.forcedOn(["BRIGLIA_EXPERIMENTAL_PHONE": "true"]) && !PhoneExperiment.forcedOn(["BRIGLIA_EXPERIMENTAL_PHONE": "0"]))
        let defaults = RelayTiming()
        log.check("PE11 production timings: ping 30 s, backoff 1 s to 5 min, republish after 5 s, 15 s, 60 s, 5 min",
                  defaults.pingInterval == .seconds(30) && defaults.backoffBase == .seconds(1) && defaults.backoffCap == .seconds(300)
                    && defaults.republishAfter == [.seconds(5), .seconds(15), .seconds(60), .seconds(300)]
                    && defaults.publishTimeout == .seconds(10) && defaults.restFor == .seconds(60))
        let address = RelayAddress("WSS://Relay.Example.COM:8443/Path?Q=1")
        log.check("PE12 one parser for the dialled address and the address NIP-42 names",
                  address?.secure == true && address?.host == "relay.example.com" && address?.port == 8443 && address?.resource == "/Path?Q=1"
                    && address?.canonical == "wss://relay.example.com:8443/Path?Q=1" && RelayAddress("ws://a.example")?.port == 80
                    && RelayAddress("ws://a.example")?.resource == "/" && RelayAddress("wss://a.example:0443/")?.port == 443
                    && RelayAddress("wss://a.example:443/") == RelayAddress("WSS://A.example") && RelayAddress("wss://a.example:70000") == nil)
    }
}
