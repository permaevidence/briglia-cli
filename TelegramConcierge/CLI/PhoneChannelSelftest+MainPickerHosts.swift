import BrigliaLink
import Foundation

extension PhoneChannelSelftest {
    static func mainPickerHostsArguments(_ args: [String], image: String, environment: [String: String]) -> Bool {
        let name = URL(fileURLWithPath: image).lastPathComponent
        return name.hasPrefix("briglia-mw-") && name.utf8.count > "briglia-mw-".utf8.count &&
            environment["BRIGLIA_BLOB_GUARD"] == "1" && environment[ComputerPeer.guardKey] == nil &&
            !environment.keys.contains(where: { $0.hasPrefix("BRIGLIA_SELFTEST_") }) &&
            args.elementsEqual([image, "__phone-channel-selftest", "--only", mainPickerHostsGroup], by: LinkText.same)
    }

    // Public keys and synthetic projections only. No Link, manager, store
    // or provider is needed to exercise the exact request and reply.
    @MainActor static func mainPickerHosts(_ log: TransportLog) async throws {
        typealias Hosts = PhonePickerHosts
        typealias Access = PickerService.Access
        typealias Denied = PhoneRequestValidity.Revoked
        let args = CommandLine.arguments
        let image = UpgradeService.executableURL.path
        let env = ProcessInfo.processInfo.environment
        log.check("MPH01 only the private direct invocation selects these controls",
            mainPickerHostsArguments(args, image: image, environment: env) &&
            !mainPickerHostsArguments(args + ["--child"], image: image, environment: env) &&
            !mainPickerHostsArguments(args, image: image, environment: [:]) &&
            !mainPickerArguments(args, image: image, environment: env) &&
            !mainPickerPreparationArguments(args, image: image, environment: env) &&
            !groups.contains(mainPickerHostsGroup))

        let main = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let phone = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        let other = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        let target = try AssistantIdentity(id: "default", generation: "ac000001-1234-4567-8123-456789abcdef", key: main)
        let scope = PickerService.Scope(computer: main, target: target)
        let grant = UpgradeAuthority.phone(device: phone.hex, pairing: String(repeating: "a", count: 32),
                                           generation: 4, link: main.hex, wipe: 2)
        let validity = PhoneRequestValidity()
        func caller(_ device: LinkPublicKey, id: String = "lookup", pairing: Int64 = 4, wipe: Int64 = 2,
                    token: PhoneRequestValidity? = nil) -> PhoneRequestContext {
            .init(device: device, requestID: id, pairingGeneration: pairing, wipeGeneration: wipe, validity: token ?? validity)
        }
        let context = caller(phone)
        let access = try Access.phone(scope: scope, authority: grant, context: context)
        let basis = try PickerBasis(computer: main, target: target, basis: String(repeating: "b", count: 64))
        let changed = try PickerBasis(computer: main, target: target, basis: String(repeating: "c", count: 64))
        let query = try PickerHostQuery(context: basis, model: "vendor/proposed")
        let request = try ControlMessage(content: query.request(id: context.requestID).encoded())
        func project(_ message: ControlMessage) -> Hosts? {
            Hosts(message, context: context, assistant: main, access: access)
        }
        guard let hosts = project(request) else { throw Denied() }
        log.check("MPH02 canonical host inquiry is independent of snapshot, directory and priced listing",
            hosts.query == query && hosts.request == request && request.requestClass == .inquiry &&
            !AssistantDiscovery.wantsPicker(request) && !AssistantDiscovery.wantsDirectory(request) &&
            !PhoneStateSnapshot.isListingForm(request) && !PhoneDiscovery.preparationRequest(request, context) &&
            (try? PhonePickerRead.Query.main(request, context: context, assistant: main, access: access)) == nil)

        let old = try ControlMessage(content: #"{"t":"state_get","id":"lookup","sections":["hosts"]}"#)
        let priced = try ControlMessage(content: #"{"t":"state_get","id":"lookup","sections":["hosts"],"provider":"openrouter"}"#)
        let bare = try ControlMessage(content: #"{"t":"state_get","id":"lookup","sections":["hosts"],"caps":["picker_v2"]}"#)
        let provider = try AssistantDiscovery.pickerRequest(id: context.requestID)
        let directory = try AssistantDiscovery.directoryRequest(id: context.requestID)
        log.check("MPH03 old hosts and other opt-ins cannot start a proposed lookup",
            [old, priced, bare, provider, directory].allSatisfy { project($0) == nil } &&
            !PhoneStateSnapshot.isListingForm(old) && PhoneStateSnapshot.isListingForm(priced))
        func variant(_ before: String, _ after: String) -> ControlMessage? {
            try? ControlMessage(content: request.encoded().replacingOccurrences(of: before, with: after))
        }
        let mixed = variant(#""picker_v2""#, #""picker_v2","computer_v1""#)
        let repeated = variant(#""picker_v2""#, #""picker_v2","picker_v2""#)
        log.check("MPH04 even decodable combined or duplicate capabilities are rejected",
            mixed != nil && repeated != nil && mixed.flatMap(project) == nil && repeated.flatMap(project) == nil)
        log.check("MPH05 malformed, filtered, unsafe and oversized requests never project",
            variant(#"["hosts"]"#, #"["hosts","providers"]"#) == nil &&
            variant(#""host_query":"#, #""provider":"openrouter","host_query":"#) == nil &&
            variant("proposed", String(repeating: "x", count: 301)) == nil &&
            variant("proposed", "../other").flatMap(project) == nil &&
            variant("vendor/proposed", "sk-fake-input").flatMap(project) == nil)
        let wrong = [caller(other), caller(phone, id: "different"), caller(phone, pairing: 5),
                     caller(phone, wipe: 3), caller(phone, token: PhoneRequestValidity())]
        log.check("MPH06 caller, request, pairing, wipe and transport identity must all match",
            wrong.allSatisfy { Hosts(request, context: $0, assistant: main, access: access) == nil } &&
            Hosts(request, context: context, assistant: main, access: Access(scope: scope, authority: grant)) == nil &&
            Hosts(request, context: context, assistant: main, access: Access(scope: scope, authority: .app)) == nil)
        func ask(_ computer: LinkPublicKey, _ identity: AssistantIdentity) throws -> ControlMessage {
            let value = try PickerBasis(computer: computer, target: identity, basis: basis.basis)
            return try PickerHostQuery(context: value, model: query.model).request(id: context.requestID)
        }
        let replacement = try AssistantIdentity(id: "default", generation: "next", key: main)
        let foreign = try AssistantIdentity(id: "default", generation: target.generation, key: other)
        let extra = try AssistantIdentity(id: "work", generation: "another", key: other)
        let mismatched = try [ask(main, replacement), ask(other, foreign), ask(main, extra)]
        log.check("MPH07 another main, generation, extra or receiving link cannot supply scope",
            mismatched.allSatisfy { project($0) == nil } &&
            Hosts(request, context: context, assistant: other, access: access) == nil)

        func state(_ hosts: LinkJSON, id: String = "lookup", version: Int64 = 1) throws -> ControlMessage {
            try ControlMessage(.state, [.init("id", .string(id)), .init("v", .integer(version)),
                                        .init("sections", .object([.init("hosts", hosts)]))])
        }
        let legacy = PhoneStateSnapshot.hosts(store: [:])
        let original = try state(legacy)
        let proposed = try PickerService.routerModel(query.model, [:])
        let row = try PickerHosts.Row(slug: "sample", name: "Sample", degraded: true)
        let listing = try PickerHosts(query: query, model: proposed, rows: [row])
        var calls = 0
        @MainActor func reply(_ original: ControlMessage, _ value: PickerHosts?,
                              lifetime: PhoneRequestValidity = PhoneRequestValidity(),
                              current: @MainActor () throws -> PickerBasis,
                              during: @MainActor () -> Void = {}) async -> ControlMessage {
            await hosts.reply(to: original, lifetime: lifetime, current: current) { received in
                guard received == query else { throw Denied() }
                calls += 1
                await Task.yield()
                during()
                return value
            }
        }
        let success = await reply(original, listing, current: { basis })
        let decoded = try AssistantDiscovery.hosts(in: ControlMessage(content: success.encoded()), for: request, assistant: main)
        let expected = try AssistantDiscovery.adding(listing, to: original, for: request)
        log.check("MPH08 exact proposed model and bounded rows append to the inactive legacy section",
            success == expected && decoded == listing && calls == 1 &&
            success.value("sections")?.member("hosts")?.member("applies") == .bool(false) &&
            success.value("sections")?.members?.count == 1 && !success.carriesSecret)
        let saved = try PickerService.routerModel("vendor/current", [:])
        let router = try PickerProvider(id: "openrouter", label: "OpenRouter", model: saved.id, effort: .high, models: [saved])
        let snapshot = try PickerSnapshot(context: basis, providers: [router], active: router.id)
        let choice = try PickerSelection(provider: router.id, model: query.model, effort: .high, host: .company(row.slug))
        let missing = try PickerSelection(provider: router.id, model: query.model, effort: .high, host: .company("absent"))
        log.check("MPH09 the proposed choice still requires a matching offered company",
            !snapshot.accepts(choice) && snapshot.accepts(choice, listing: decoded) && !snapshot.accepts(missing, listing: decoded))
        let closed = [PickerHosts.Failure.timeout, .unavailable]
        var failures: [PickerHosts] = []
        for reason in closed {
            let result = await reply(original, PickerHosts(query: query, failure: reason), current: { basis })
            if let value = try AssistantDiscovery.hosts(in: result, for: request, assistant: main) { failures.append(value) }
        }
        log.check("MPH10 typed provider failures carry no rows or model",
            failures == closed.map { PickerHosts(query: query, failure: $0) })
        let before = calls
        let denied = await reply(original, listing, current: { throw Denied() })
        let stale = await reply(original, listing, current: { changed })
        let revoked = PhoneRequestValidity()
        revoked.revoke()
        let refused = await reply(original, listing, lifetime: revoked, current: { basis })
        log.check("MPH11 stale basis, missing owner and prior revocation prevent lookup",
            denied == original && stale == original && refused == original && calls == before)
        let invalid = try [state(legacy, id: "other"), state(legacy, version: 2), state(.object([])),
                           state(.object([.init("omitted", .string("too_large"))])), success]
        var unchanged = true
        for value in invalid {
            let result = await reply(value, listing, current: { basis })
            if result != value { unchanged = false }
        }
        log.check("MPH12 omitted, malformed, stale and decorated states stay byte identical", unchanged && calls == before)
        let large = try state(.object([.init("applies", .bool(true)), .init("model", .string(String(repeating: "x", count: 23_800)))]))
        let limited = await reply(large, listing, current: { basis })
        log.check("MPH13 an oversized extension cannot displace legacy bytes",
            limited == large && (try? AssistantDiscovery.adding(listing, to: large, for: request)) == nil)
        let previous = try PickerHostQuery(context: basis, model: saved.id)
        let otherListing = try PickerHosts(query: previous, model: saved, rows: [row])
        let wrongModel = await reply(original, otherListing, current: { basis })
        let noResult = await reply(original, nil, current: { basis })
        let late = await reply(original, PickerHosts(query: query, failure: .stale), current: { basis })
        log.check("MPH14 no fallback to the active model or to a missing or stale listing",
            wrongModel == original && noResult == original && late == original)
        var now = basis
        let rotated = await reply(original, listing, current: { now }, during: { now = changed })
        log.check("MPH15 basis rotation while suspended withholds all rows", now == changed && rotated == original)
        var admitted = true
        let lost = await reply(original, listing, current: {
            guard admitted else { throw Denied() }
            return basis
        }, during: { admitted = false })
        log.check("MPH16 late owner or roster denial preserves the exact original", !admitted && lost == original)
        let route = PhoneRequestValidity()
        let disconnected = await reply(original, listing, lifetime: route, current: { basis }, during: { route.revoke() })
        log.check("MPH17 loss of the original route during lookup suppresses the extension",
            !route.isValid && disconnected == original)
        let unsafe = try PickerHosts.Row(slug: "sample", name: "https://example.invalid", degraded: false)
        let rejected = try PickerHosts(query: query, model: proposed, rows: [unsafe])
        let withheld = await reply(original, rejected, current: { basis })
        let invalidModel = await reply(original, PickerHosts(query: query, failure: .invalid), current: { basis })
        log.check("MPH18 unsafe provider text and invalid input stay out of the reply",
            withheld == original && invalidModel == original)
        let cancelled = await Task { @MainActor in
            await hosts.reply(to: original, lifetime: PhoneRequestValidity(), current: { basis }) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return listing
            }
        }.value
        log.check("MPH19 cancellation after lookup cannot publish rows", cancelled == original && !Task.isCancelled)
        let removed = await reply(original, listing, current: { basis }, during: { validity.revoke() })
        log.check("MPH20 caller revocation during lookup cannot authorize another reply",
            !validity.isValid && removed == original && project(request) == nil)
    }
}
