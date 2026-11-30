import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Phone polish plan v4: the push endpoint (§2) and the relay default (§3a).
// `host-push` runs pushPolish; `host-relays` runs relayDefaultPolish.

extension PhoneChannelSelftest {
    static let workerAddress = "https://briglia-push.permaevidence.workers.dev"

    /// PP1–PP3: the address rule, the local override and the ping shape.
    @MainActor static func pushPolish(_ log: TransportLog) {
        let accepted = [workerAddress, "https://push.example.org/", "https://a.b.example"]
        let refused = [
            "http://push.example.org", "https://1.2.3.4", "https://[2001:db8::1]", "https://push.example.org:8443",
            "https://push.example.org/x", "https://push.example.org/?a=1", "https://u@push.example.org", "https://push.example.org/#f",
            "https://localhost", "push.example.org", "",
        ]
        let badAccepted = refused.filter { PhoneDelivery.pushEndpoint($0) != nil }
        let goodRefused = accepted.filter { PhoneDelivery.pushEndpoint($0) == nil }
        log.check("PP1 the push address rule: https, a host name with a dot, port 443, no path, query, fragment or user information",
                  badAccepted.isEmpty && goodRefused.isEmpty, "accepted wrongly \(badAccepted), refused wrongly \(goodRefused)")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-polish-push-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let standard = PhoneDelivery.pushChoice(in: dir)
        let savedOwn = (try? PhoneDelivery.savePushOverride("https://push.example.org", in: dir)) != nil
        let own = PhoneDelivery.pushChoice(in: dir)
        let file = dir.appendingPathComponent(PhoneDelivery.pushOverrideFileName)
        try? Data("{not json".utf8).write(to: file)
        let damaged = PhoneDelivery.pushChoice(in: dir)
        try? JSONEncoder().encode("http://push.example.org").write(to: file)
        let plain = PhoneDelivery.pushChoice(in: dir)
        let reset = (try? PhoneDelivery.savePushOverride(nil, in: dir)) != nil
        let after = PhoneDelivery.pushChoice(in: dir)
        func isUnusable(_ c: PhoneDelivery.PushChoice) -> Bool { if case .unusableOverride = c.source { return true }; return false }
        log.check("PP2 the override: none → the Worker (default); set → it (set by you); damaged or not https → the Worker, said as unusable, never as chosen; reset → the Worker",
                  standard.endpoint?.base == workerAddress && standard.source == .standard
                      && savedOwn && own.endpoint?.base == "https://push.example.org" && own.source == .own
                      && damaged.endpoint?.base == workerAddress && isUnusable(damaged) && damaged.label.contains("cannot be used")
                      && plain.endpoint?.base == workerAddress && isUnusable(plain)
                      && reset && after.source == .standard && !FileManager.default.fileExists(atPath: file.path),
                  "\(standard) \(own) \(damaged) \(plain) \(after)")

        func registration(_ token: String, _ capability: String, _ environment: String = "sandbox") -> PhonePushRegistration {
            PhonePushRegistration(key: "k", pairing: 1, token: token, capability: capability, environment: environment, at: 0)
        }
        let token = String(repeating: "ab", count: 32)
        let mac = String(repeating: "Q", count: 42)
        let good = [registration(token, "v1.20422." + mac + "A"), registration(token, "v1.0." + mac + "E"),
                    registration(String(repeating: "f", count: 200), "v1.7." + mac + "w", "production")]
        let bad = [
            registration(token.uppercased(), "v1.20422." + mac + "A"), registration(String(token.dropLast()), "v1.20422." + mac + "A"),
            registration(String(repeating: "f", count: 201), "v1.20422." + mac + "A"), registration(token, "v1.020422." + mac + "A"),
            registration(token, "v1.20422." + mac), registration(token, "v1.20422." + mac + "B"), registration(token, "v2.20422." + mac + "A"),
            registration(token, "v1.20422." + mac + "A", "staging"), registration(token, "v1..20422." + mac + "A"),
            registration(token, "v1.20422." + mac + "="),
        ]
        log.check("PP3 pings only for the Worker's spelling: lower-case hex token of 64–200, v1.<day without leading zeros>.<43 base64url, unused bits zero>, a known environment",
                  good.allSatisfy(PhoneDelivery.pingable) && !bad.contains(where: PhoneDelivery.pingable),
                  "good \(good.map(PhoneDelivery.pingable)) bad \(bad.map(PhoneDelivery.pingable))")
    }

    /// PP4: a registration not in the Worker's shape is saved and answered
    /// `ok` as before, is never pinged, and is counted once, not per look.
    @MainActor static func pushMalformed(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ endpoint: FakeBlobHost, _ seam: BlobEndpoint) async {
        let world = ChannelWorld(log, group, tick: 1_000, adjust: { $0.pushEndpoint = seam })
        guard await world.startPaired(),
              let register = try? ControlMessage(.pushRegister, [
                  .init("id", .string("push-bad")), .init("token", .string("not-hex")),
                  .init("capability", .string("cap-not-the-workers")), .init("environment", .string("sandbox")),
              ]) else {
            log.check("PP4 a phone paired", false); await world.stop(); return
        }
        let phone = world.phones[0]
        try? await phone.simulator.request(register)
        let answered = await transportEventually(10) { phone.reports.outcomes.contains("result") }
        await phone.simulator.stop()
        await transportPause(0.5)
        let before = endpoint.pings.count
        world.clock.advance(seconds: 60)
        await sendInitiated(world, "PP4 absent phone", waitForRelay: false)
        await lookAfter(world, 6)
        await sendInitiated(world, "PP4 again", waitForRelay: false)
        await lookAfter(world, 6)
        let counts = world.service.delivery.counts
        log.check("PP4 a registration not in the Worker's shape: saved and answered (registrations 1), no ping sent, counted once over several due looks",
                  answered && counts.registrations == 1 && endpoint.pings.count == before && counts.pings == 0 && counts.registrationsUnpingable == 1,
                  "\(counts) pings \(before)→\(endpoint.pings.count)")
        await world.stop()
    }

    /// PR1–PR2: the release's default relay set leaves out the relay that
    /// stopped answering, keeps BrigliaLink's table, and a pairing code
    /// names the set by index.
    @MainActor static func relayDefaultPolish(_ log: TransportLog) {
        let set = ConversationManager.phoneReleaseDefaultRelays
        log.check("PR1 the default relay set: primal, snort, ditto, coinos (indices 0, 1, 3, 4 of the unchanged shared table); nostr.oxtr.dev not in it",
                  set == ["wss://relay.primal.net", "wss://relay.snort.social", "wss://relay.ditto.pub", "wss://relay.coinos.io"]
                      && LinkRelays.known.count == 8 && LinkRelays.known[2] == "wss://nostr.oxtr.dev" && !set.contains("wss://nostr.oxtr.dev"),
                  "\(set)")
        let lab = ["ws://127.0.0.1:41000"]
        log.check("PR1b with no laboratory and no selftest override the default set is the release set; a laboratory's set or the override wins",
                  ConversationManager.phoneDefaultRelays(forced: nil, lab: []) == set
                      && ConversationManager.phoneDefaultRelays(forced: nil, lab: lab) == lab
                      && ConversationManager.phoneDefaultRelays(forced: ["ws://127.0.0.1:41001"], lab: lab) == ["ws://127.0.0.1:41001"],
                  "\(ConversationManager.phoneDefaultRelays(forced: nil, lab: []))")
        var entropy = SystemEntropy()
        let offer = try? PairingOffer(assistant: LinkSecretKey.generate(entropy: &entropy).publicKey, relays: set,
                                      secret: Array(repeating: 9, count: PairingOffer.secretBytes), name: "Bree", expiresAt: 1_800_000_600)
        let payload = (try? offer?.payload()) ?? nil
        let decoded = payload.flatMap { try? PairingOffer(payload: $0) }
        log.check("PR2 a pairing code for the default set says r=0,1,3,4 and reads back as the same four addresses",
                  payload?.contains("&r=0,1,3,4&") == true && decoded != nil && decoded?.relays == offer?.relays
                      && decoded?.relays.count == 4, "\(payload ?? "no payload") decoded \(String(describing: decoded?.relays))")
    }
}
