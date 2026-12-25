import BrigliaLink
import Foundation
import NIOPosix

// All checks, including the public codec checks, belong to host-push-route.
extension PhoneChannelSelftest {
    static let routeHint = "0123456789abcdef0123456789abcdef"
    private static let routeToken = "0abc1234"

    static func routeRegistration(_ id: String, hint: String?) throws -> ControlMessage {
        var fields: [LinkJSON.Member] = [
            .init("id", .string(id)), .init("token", .string(pushToken(routeToken))),
            .init("capability", .string(pushCapability(routeToken))), .init("environment", .string("sandbox"))
        ]
        if let hint { fields.append(.init("notification_route", .string(hint))) }
        return try ControlMessage(.pushRegister, fields)
    }

    private static func routeState(_ id: String, extra: [LinkJSON.Member] = [], version: Int64 = 1) throws -> ControlMessage {
        let fields = [LinkJSON.Member("lines", .array([.string("unchanged")]))] + extra
        return try ControlMessage(.state, [
            .init("id", .string(id)), .init("v", .integer(version)),
            .init("sections", .object([.init("assistants", .object(fields))]))
        ])
    }

    private static func routeCodec(_ log: TransportLog) throws {
        let ask = try AssistantDiscovery.pushRouteRequest(id: "q")
        let old = try routeState("q")
        let reply = try AssistantDiscovery.addingPushRoute(to: old, for: ask)
        let yes = LinkJSON.Member("push_route_v1", .bool(true))
        func supported(_ state: ControlMessage, _ request: ControlMessage) -> Bool {
            (try? AssistantDiscovery.supportsPushRoute(in: state, for: request)) == true
        }
        log.check("PR1 safe independent inquiry",
                  ask.encoded() == #"{"t":"state_get","id":"q","sections":["assistants"],"caps":["push_route_v1"]}"#
                    && ask.requestClass == .inquiry && !AssistantDiscovery.wantsDirectory(ask) && !AssistantDiscovery.wantsPicker(ask))
        let decoded = try ControlMessage(content: reply.encoded())
        log.check("PR2 only the boolean is appended, after the old lines",
                  decoded.encoded() == #"{"t":"state","id":"q","v":1,"sections":{"assistants":{"lines":["unchanged"],"push_route_v1":true}}}"#
                    && supported(decoded, ask))
        let omitted = try ControlMessage(content: #"{"t":"state","id":"q","v":1,"sections":{"assistants":{"omitted":"too_large"}}}"#)
        let absent = try ControlMessage(content: #"{"t":"state","id":"q","v":1,"sections":{}}"#)
        let legacy = try AssistantDiscovery.directoryRequest(id: "q")
        let wrongSection = try ControlMessage(content: #"{"t":"state_get","id":"q","sections":["providers"],"caps":["push_route_v1"]}"#)
        log.check("PR3 absence, omission and other capabilities never opt in",
                  !supported(old, ask) && !supported(absent, ask) && !supported(omitted, ask) && !supported(reply, legacy)
                    && !supported(reply, wrongSection) && (try? AssistantDiscovery.addingPushRoute(to: old, for: legacy)) == nil
                    && (try? AssistantDiscovery.addingPushRoute(to: omitted, for: ask)) == nil
                    && (try? AssistantDiscovery.addingPushRoute(to: absent, for: ask)) == nil)
        let fresh = try AssistantDiscovery.pushRouteRequest(id: "fresh")
        let future = try routeState("q", extra: [yes], version: 2)
        log.check("PR4 late reply, wrong version or wrong message type cannot negotiate",
                  !supported(reply, fresh) && !supported(future, ask) && !supported(ask, ask)
                    && (try? AssistantDiscovery.addingPushRoute(to: old, for: fresh)) == nil)
        let bad: [LinkJSON] = [.null, .bool(false), .string("true"), .integer(1), .object([]), .array([])]
        let invalid = try bad.map { try routeState("q", extra: [.init("push_route_v1", $0)]) }
        let repeated = try routeState("q", extra: [yes, yes])
        let hidden = try routeState("q", extra: [.init("omitted", .string("too_large")), yes])
        log.check("PR5 no coercion, duplicate or omitted positives",
                  (invalid + [repeated, hidden]).allSatisfy { !supported($0, ask) }
                    && (try? AssistantDiscovery.addingPushRoute(to: reply, for: ask)) == nil)
        let large = try routeState("q", extra: [.init("other", .string(String(repeating: "x", count: 24_000)))])
        log.check("PR6 oversized decoration is refused", (try? AssistantDiscovery.addingPushRoute(to: large, for: ask)) == nil)

        let plain = try routeRegistration("p", hint: nil)
        let token = pushToken(routeToken), cap = pushCapability(routeToken)
        let prefix = #"{"t":"push_register","id":"p","token":"\#(token)","capability":"\#(cap)","environment":"sandbox""#
        log.check("PR7 non-negotiated registration bytes are unchanged", plain.encoded() == prefix + "}")
        let routed = try routeRegistration("p", hint: routeHint)
        let back = try ControlMessage(content: routed.encoded())
        log.check("PR8 optional field stays a numbered phone mutation with no value in descriptions",
                  back == routed && back.text("notification_route") == routeHint && back.requestClass == .mutation
                    && back.transport(sentBy: .phone) == .numbered && back.transport(sentBy: .assistant) == nil
                    && !String(reflecting: back).contains(routeHint) && !back.carriesSecret)
        let invalidHints = ["", String(routeHint.dropLast()), routeHint + "0", routeHint.uppercased(),
                            "g" + String(routeHint.dropFirst()), String(repeating: "é", count: 16),
                            String(routeHint.dropLast(2)) + "\r\n", " " + String(routeHint.dropFirst())]
        let badValues = invalidHints.map { LinkJSON.string($0) } + [.null, .integer(1), .bool(true), .object([]), .array([])]
        let fields = Array((plain.json.members ?? []).dropFirst())
        log.check("PR9 wire and builder refuse malformed or null hints without echoing them", badValues.allSatisfy { value in
            let field = LinkJSON.Member("notification_route", value)
            guard (try? ControlMessage(.pushRegister, fields + [field])) == nil else { return false }
            do {
                _ = try ControlMessage(content: prefix + #","notification_route":"# + value.encoded() + "}")
                return false
            } catch ControlFailure.shape("notification_route") { return true }
            catch { return false }
        })
        let field = LinkJSON.Member("notification_route", .string(routeHint))
        let duplicate = String(routed.encoded().dropLast()) + #","notification_\u0072oute":"\#(routeHint)"}"#
        log.check("PR10 duplicate hints refused even after unescaping",
                  (try? ControlMessage(.pushRegister, fields + [field, field])) == nil
                    && (try? ControlMessage(content: duplicate)) == nil)
    }

    @MainActor
    static func routeInquiry(_ world: ChannelWorld, _ phone: TransportPhone, _ ask: ControlMessage) async throws -> ControlMessage {
        world.store.stateReply = { try? routeState($0.requestID ?? "") }
        try await phone.simulator.request(ask)
        func answer() -> ControlMessage? {
            for case .notice(let text) in phone.reports.reports {
                if let state = try? ControlMessage(content: text), state.type == .state, state.requestID == ask.requestID { return state }
            }
            return nil
        }
        guard await transportEventually(10, { answer() != nil }), let state = answer() else { throw PhonePrivateFile.Unknown() }
        return state
    }
}

extension PhoneChannelSelftest {
    @MainActor
    static func hostPushRoute(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let endpoint = FakeBlobHost(loop: group.next())
        do {
            try routeCodec(log)
            try await endpoint.start()
            let seam = try BlobEndpoint(loopback: endpoint.base + "/")
            let world = ChannelWorld(log, group, tick: 3_600_000, adjust: { $0.pushEndpoint = seam })
            do {
                try await routeDelivery(log, world, endpoint, seam)
            } catch { log.check("PR delivery setup and transitions", false) }
            await world.stop()
            await extraPushRoute(log, group, seam)
        } catch { log.check("PR codec and loopback setup", false) }
        await endpoint.stop()
    }

    @MainActor
    private static func routeDelivery(_ log: TransportLog, _ world: ChannelWorld, _ endpoint: FakeBlobHost,
                                      _ seam: BlobEndpoint) async throws {
        guard await world.startPaired(), let device = world.service.pairedPhones()?.first else { throw PhonePrivateFile.Unknown() }
        let phone = world.phones[0]
        let directory = try AssistantDiscovery.directoryRequest(id: "old")
        let old = try await routeInquiry(world, phone, directory)
        log.check("PR11 directory capability alone leaves the original state unchanged", old == (try? routeState("old")))
        let supervisor = world.service.delivery
        supervisor.files.setUnreadableForTesting(PhoneSideFiles.pushFileName, true)
        supervisor.load()
        let blocked = try AssistantDiscovery.pushRouteRequest(id: "blocked")
        let unavailable = try await routeInquiry(world, phone, blocked)
        log.check("PR11a unreadable registration storage suppresses the flag",
                  supervisor.push == nil && unavailable == (try? routeState("blocked")))
        supervisor.files.setUnreadableForTesting(PhoneSideFiles.pushFileName, false)
        supervisor.load()
        let ask = try AssistantDiscovery.pushRouteRequest(id: "live")
        let state = try await routeInquiry(world, phone, ask)
        guard try AssistantDiscovery.supportsPushRoute(in: state, for: ask) else { throw PhonePrivateFile.Unknown() }
        try await phone.simulator.request(routeRegistration("registered", hint: routeHint))
        guard await transportEventually(10, { phone.reports.outcomes.contains("result") }),
              let saved = world.service.delivery.registration(for: device) else { throw PhonePrivateFile.Unknown() }
        let prior = world.service.pingIsCurrent(saved)
        log.check("PR12 negotiated registration belongs to the authenticated phone and pairing",
                  saved.notificationRoute == routeHint && saved.key == device.key.hex && saved.pairing == device.pairingGeneration && prior())
        let leaked = LinkFile.allCases.contains { file in
            world.fileBytes(file.rawValue)?.range(of: Data(routeHint.utf8)) != nil
        }
        log.check("PR13 hint stays out of receipts, outgoing log, chat, results and diagnostics",
                  !leaked && world.store.order.isEmpty && !world.shown().contains { $0.contains(routeHint) }
                    && !String(reflecting: saved).contains(routeHint))
        await phone.simulator.stop()
        await world.restart()
        let service = world.service
        let delivery = service.delivery
        let current = service.pingIsCurrent(saved)
        var different = saved
        different.notificationRoute = nil
        log.check("PR14 restart retains the binding but ends prior work",
                  !prior() && current() && !service.pingIsCurrent(different)() && delivery.registration(for: device) == saved)
        let token = pushToken(routeToken), cap = pushCapability(routeToken)
        let body = Array(#"{"capability":"\#(cap)","environment":"sandbox","token":"\#(token)"}"#.utf8)
        endpoint.expectPingRoute(routeHint)
        guard service.post("first", only: device.key) == .taken else { throw PhonePrivateFile.Unknown() }
        service.tickForTesting()
        let sent = await transportEventually(10) { delivery.lastPingOK == true }
        log.check("PR15 exactly one route header, unchanged sorted body and POST path",
                  sent && endpoint.pingRoutesMatched && endpoint.pings == [body]
                    && endpoint.requests.map(\.method) == ["POST"] && endpoint.requests.map(\.path) == ["/ping"])

        // Inject through the real numbered intake, with the simulator stopped.
        func submit(_ number: Int64, _ hint: String?) throws {
            let id = "replace-\(number)"
            let request = try routeRegistration(id, hint: hint)
            guard let wrap = world.handMade(.control(request), number: number, id: id),
                  let set = service.currentSetForTesting() else { throw PhonePrivateFile.Unknown() }
            service.deliverForTesting(.wrap(wrap, relay: 0), from: set)
        }
        delivery.files.failSavesForTesting(of: PhoneSideFiles.pushFileName)
        try submit(2, nil)
        log.check("PR16 failed replacement retains the last committed registration",
                  delivery.counts.registrationsRefused == 1 && current())
        try submit(3, nil)
        guard let legacy = delivery.registration(for: device) else { throw PhonePrivateFile.Unknown() }
        log.check("PR17 same-token legacy registration removes the hint and invalidates queued work",
                  legacy.notificationRoute == nil && legacy.token == saved.token && !current()
                    && PhonePushDocument.registrations(in: delivery.files) == [legacy])
        endpoint.expectPingRoute(nil)
        let stale = await PhonePush.ping(saved, endpoint: seam, group: world.group, permission: nil, current: current)
        log.check("PR18 stale ping rejected at HTTP handoff", !stale && endpoint.pings == [body])
        world.clock.advance(seconds: 60)
        guard service.post("second", only: device.key) == .taken else { throw PhonePrivateFile.Unknown() }
        service.tickForTesting()
        let second = await transportEventually(10) { endpoint.pings.count == 2 }
        log.check("PR19 legacy ping has no route header and the identical body",
                  second && endpoint.pingRoutesMatched && endpoint.pings == [body, body])

        try submit(4, routeHint)
        guard let restored = delivery.registration(for: device), restored.notificationRoute == routeHint else {
            throw PhonePrivateFile.Unknown()
        }
        let beforeWipe = service.pingIsCurrent(restored)
        log.check("PR20 wipe ends old work while keeping the current pairing's registration",
                  beforeWipe() && service.wipe() == .taken && !beforeWipe() && delivery.registration(for: device) == restored)
        let afterWipe = service.pingIsCurrent(restored)
        log.check("PR21 removal cancels pending delivery and deletes the private registration",
                  afterWipe() && service.unpair(device.key) == .taken && !afterWipe()
                    && PhonePushDocument.registrations(in: delivery.files)?.isEmpty == true)
        try routeStorage(log, delivery.files, device, restored)
    }

    @MainActor
    private static func routeStorage(_ log: TransportLog, _ files: PhoneSideFiles, _ device: LinkDevice,
                                     _ registration: PhonePushRegistration) throws {
        let reader = PhoneDeliverySupervisor(files: files, rules: PhoneDeliveryRules())
        let name = PhoneSideFiles.pushFileName
        var wrong = registration
        wrong.pairing += 1
        guard files.save(PhonePushDocument(phones: [wrong]), name) else { throw PhonePrivateFile.Unknown() }
        reader.load()
        log.check("PR22 same key under a different pairing cannot use a stale route",
                  reader.push == [wrong] && reader.registration(for: device) == nil)
        var other = registration
        other.key = String(repeating: "b", count: 64)
        guard files.save(PhonePushDocument(phones: [wrong, other]), name) else { throw PhonePrivateFile.Unknown() }
        reader.load()
        log.check("PR22a neither a matching key nor a matching generation alone selects a destination",
                  reader.push?.count == 2 && reader.registration(for: device) == nil)
        reader.dropUnpaired([device])
        log.check("PR23 re-pairing prunes the stale registration", PhonePushDocument.registrations(in: files)?.isEmpty == true)
        guard files.save(PhonePushDocument(phones: [registration, registration]), name) else { throw PhonePrivateFile.Unknown() }
        reader.load()
        log.check("PR24 ambiguous disk registrations are ineligible", reader.registration(for: device) == nil)

        var legacy = other
        legacy.notificationRoute = nil
        let bytes = try JSONEncoder().encode(PhonePushDocument(phones: [registration, legacy]))
        let text = String(decoding: bytes, as: UTF8.self)
        let quoted = LinkJSON.string(routeHint).encoded()
        var sanitized = registration
        sanitized.notificationRoute = nil
        var kept = true
        for bad in ["null", "true", "{}", #""ABC""#, LinkJSON.string(routeHint + "\n").encoded()] {
            try files.write(name, Array(text.replacingOccurrences(of: quoted, with: bad).utf8))
            reader.load()
            if reader.push != [sanitized, legacy] { kept = false }
        }
        log.check("PR25 invalid disk hints omitted without losing old registrations", kept)
        let double = text.replacingOccurrences(of: quoted, with: quoted + #","notificationRoute":null"#)
        try files.write(name, Array(double.utf8))
        reader.load()
        let refused = !reader.register(device: device, token: legacy.token, capability: legacy.capability,
                                       environment: legacy.environment, now: LinkTime(milliseconds: 0))
        log.check("PR26 duplicate disk fields disable push without overwriting the damaged file",
                  refused && reader.push == nil && (try? Data(contentsOf: files.directory.appendingPathComponent(name))) == Data(double.utf8))
    }
}
