import BrigliaLink
import Foundation

extension PhoneChannelSelftest {
    static func mainEnrollmentLiveArguments(_ args: [String], image: String, environment: [String: String]) -> Bool {
        let name = URL(fileURLWithPath: image).lastPathComponent
        return name.hasPrefix("briglia-mw-") && name.utf8.count > "briglia-mw-".utf8.count &&
            environment["BRIGLIA_BLOB_GUARD"] == "1" && environment[ComputerPeer.guardKey] == nil &&
            !environment.keys.contains(where: { $0.hasPrefix("BRIGLIA_SELFTEST_") }) &&
            args.elementsEqual([image, "__phone-channel-selftest", "--only", mainEnrollmentLiveGroup], by: LinkText.same)
    }

    // Public synthetic identities and a disposable sealed ledger. No Link
    // service, owner, socket, offer, or registration is created here.
    @MainActor static func mainEnrollmentLive(_ log: TransportLog) async throws {
        let args = CommandLine.arguments
        let image = UpgradeService.executableURL.path
        let env = ProcessInfo.processInfo.environment
        log.check("MEL01 private direct invocation only",
            mainEnrollmentLiveArguments(args, image: image, environment: env) &&
            !mainEnrollmentLiveArguments(args + ["--child"], image: image, environment: env) &&
            !mainEnrollmentLiveArguments(args, image: image, environment: [:]) &&
            !mainEnrollmentLiveArguments(["/tmp/briglia"] + args.dropFirst(), image: "/tmp/briglia", environment: env) &&
            !mainPickerHostedArguments(args, image: image, environment: env) &&
            !groups.contains(mainEnrollmentLiveGroup))

        let home = try operationFixtureBase().appendingPathComponent("enrollment-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try MainEnrollmentFixture(home)
        try await fixture.exercise(log)
    }
}

private struct MainEnrollmentFixture: Sendable {
    typealias Activation = PhoneOperationActivation
    typealias Session = PhoneEnrollmentSession
    typealias Coordinator = PhoneEnrollmentCoordinator
    typealias Validity = PhoneRequestValidity
    typealias Store = PhoneOperationStore
    let computer: LinkPublicKey
    let phone: LinkPublicKey
    let assistant: LinkPublicKey
    let device: LinkPublicKey
    let root: URL
    let config: URL
    let operation: AssistantOperation
    let resolved: AssistantIdentity

    init(_ home: URL) throws {
        computer = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        phone = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        assistant = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        device = try LinkPublicKey(hex: "e493dbf1c10d80f3581e4904930b1404cc6c13900ee0758474fa94abe8c4cd13")
        root = home.appendingPathComponent("data")
        config = home.appendingPathComponent("config")
        let row = try AssistantIdentity(id: "desk", generation: "ac000001-1234-4567-8123-456789abcdef", key: nil)
        operation = try AssistantOperation(operationID: "join", computer: computer, target: row,
                                           revision: 3, action: .enroll(device: device))
        resolved = try AssistantIdentity(id: row.id, generation: row.generation, key: assistant)
        try PrivateStorage.ensureDirectory(root.appendingPathComponent("machine/upgrade"))
        try PrivateStorage.ensureDirectory(config)
        try PhonePrivateFile.write(pairings(), root.appendingPathComponent(LinkFile.pairings.rawValue))
    }

    func pairings(at: Int64 = 5, pairing: Int64 = 4, wipe: Int64 = 2, ack: Int64 = 2) -> Data {
        Data("""
        {"v":1,"wipe":\(wipe),"pairings":4,"retired":[],"devices":[
        {"key":"\(phone.hex)","paired":\(at),"name":"Phone","pairing":\(pairing),
        "counter":0,"acked":0,"floor":0,"cutoff":0,"wipeAcked":\(ack)}]}
        """.utf8)
    }

    func caller(_ id: String = "item", validity: Validity = Validity(), signer: LinkPublicKey? = nil,
                pairing: Int64 = 4, wipe: Int64 = 2) -> PhoneRequestContext {
        .init(device: signer ?? phone, requestID: id, pairingGeneration: pairing, wipeGeneration: wipe, validity: validity)
    }

    func source(_ context: PhoneRequestContext) throws -> Activation {
        try Activation.fixture(root: root, configuration: config, local: root, computer: computer, context: context,
                               checkpoint: { _ in }, owner: { try context.validity.check() })
    }

    @MainActor func exercise(_ log: TransportLog) async throws {
        let context = caller()
        let sealURL = config.appendingPathComponent(Store.installation)
        let missing = try? await source(caller("early")).reopen(operation)
        log.check("MEL02 numbered reopen cannot initialize an absent store",
            try missing == nil && PhonePrivateFile.info(sealURL) == nil &&
                PhonePrivateFile.info(root.appendingPathComponent(Store.confirmed)) == nil)
        // Establish the fixture separately, as a prior preparation would.
        try await source(caller("prepare")).prepare()
        let seal = try Data(contentsOf: sealURL)
        let opened = try await source(context).reopen(operation)
        let message = try operation.request(id: context.requestID, pairing: context.pairingGeneration)
        let original = try AssistantOperation(request: message, assistant: computer, pairing: 4)
        func accepts(_ op: AssistantOperation, _ bytes: Data, association: LinkAssociation? = nil) -> Bool {
            Activation.Enrollment.accepts(op, context: context, computer: computer, association: association, seal: bytes)
        }
        let keyed = try AssistantOperation(operationID: "next", computer: computer, target: resolved,
                                            revision: 4, action: operation.action)
        log.check("MEL03 the same ready computer accepts both unkeyed and known extra targets",
            opened.store.activation?.seal == seal && accepts(original, seal) && accepts(keyed, seal))
        let pending = try Store.record("preparing")
        let foreign = try Store.encode(.array(["ready", "other"].map(LinkJSON.string)))
        let replaced: Void? = try? await source(context).reopen(expectedSeal: foreign)
        log.check("MEL04 unavailable, unfinished, foreign and substituted seals fail closed",
            !accepts(original, Data()) && !accepts(original, pending) && !accepts(original, foreign) && replaced == nil)

        func same(_ candidate: AssistantOperation, _ proposed: PhoneRequestContext) -> Bool {
            Session.sameSubmission(candidate, original: original, context: proposed, validity: context.validity,
                id: context.requestID, device: phone.hex, pairing: 4, wipe: 2)
        }
        let changed = try AssistantOperation(operationID: operation.operationID, computer: computer,
            target: operation.target, revision: 4, action: operation.action)
        let wrong = [caller(), caller("other", validity: context.validity), caller(validity: context.validity, signer: device),
                     caller(validity: context.validity, pairing: 3), caller(validity: context.validity, wipe: 1)]
        log.check("MEL05 matching ids cannot replace the original transport, context or operation",
            same(operation, context) && !same(changed, context) && wrong.allSatisfy { !same(original, $0) })
        let delegated = try LinkAssociation(computer: computer, mainPhone: phone, mainPairing: 4, target: resolved, device: device)
        let reuse = try AssistantOperation(operationID: "reuse", computer: computer, target: resolved,
                                           revision: 3, action: .enroll(device: phone))
        let edit = try AssistantOperation(operationID: "edit", computer: computer, target: resolved,
                                          revision: 3, action: .edit(name: "Other", character: nil))
        log.check("MEL06 no delegated caller, signer key reuse, management or extra-side admission",
            !accepts(original, seal, association: delegated) && !accepts(reuse, seal) && !accepts(edit, seal) &&
            !Activation.Enrollment.accepts(original, context: context, computer: assistant, association: nil, seal: seal))

        guard let current = try AssistantLink.storedPairings(Array(pairings())).devices.first else { throw Validity.Revoked() }
        let grant = UpgradeAuthority.phone(current, link: computer.hex, epoch: PhoneLinkEpoch.none, wipe: 2, switchEpoch: nil)
        let pin = Activation.Enrollment(context: context, number: 7, operation: operation, launch: .standard,
                                        grant: grant, seal: seal, installed: Data(), roster: "registry", journal: "membership")
        func verified(_ bytes: Data, reset: String = PhoneLinkEpoch.none, epoch: String? = nil) -> Bool {
            (try? pin.checkPairing(bytes, reset: reset, switchEpoch: epoch)) != nil
        }
        log.check("MEL07 same signer requires original pairing time, generation, reset, switch and wipe",
            verified(pairings()) && !verified(pairings(at: 6)) && !verified(pairings(pairing: 3)) &&
            !verified(pairings(wipe: 3, ack: 3)) && !verified(pairings(ack: 1)) &&
            !verified(pairings(), reset: "other") && !verified(pairings(), epoch: String(repeating: "a", count: 32)))

        let connection = Validity()
        let route = Validity()
        let until = LinkTime(seconds: 200)
        let session = Session(device: current, epoch: 8, connection: connection, route: route, expires: until, launch: .standard)
        func matches(_ epoch: Int, _ connection: Validity?, _ route: Validity?) -> Bool {
            session.matches(current, context: context, epoch: epoch, connection: connection, route: route)
        }
        log.check("MEL08 require the original epoch, connection and exact relay",
            matches(8, connection, route) && !matches(9, connection, route) && !matches(8, Validity(), route) &&
            !matches(8, connection, nil) && !matches(8, connection, Validity()))
        log.check("MEL09 a newer presence cannot extend the original deadline",
            session.connected(at: until) && !session.connected(at: until.adding(seconds: 1)))
        let live = Validity(permission: PhonePermission(check: { session.connected(at: until) }))
        let before = live.isValid
        await Task { @MainActor in route.revoke() }.value
        log.check("MEL10 relay loss during suspension revokes the outstanding permission",
            before && !live.isValid && connection.isValid)
        let next = Session(device: current, epoch: 8, connection: connection, route: Validity(), expires: until, launch: .standard)
        await Task { @MainActor in connection.revoke() }.value
        log.check("MEL11 session replacement cannot restore either route", !next.connected(at: until) && !live.isValid)

        hosted(log)
        try await ownership(log, context, pin, message)
        try await ledger(log, context, opened, changed)
    }

    func hosted(_ log: TransportLog) {
        let parent = HostPeer.Parent(pid: 31, seconds: 123, micros: 7)
        let replacement = HostPeer.Parent(pid: 31, seconds: 123, micros: 8)
        let features = "unified_updates,host_api_max=1,runner_v1"
        var host = HostContext.State()
        host.adopted = true
        host.headless = true
        host.hostValue = "mac-app/1"
        host.nonce = "launch"
        host.instanceID = String(repeating: "a", count: 32)
        host.features = Set(features.components(separatedBy: ","))
        host.parent = parent
        let launch = Activation.Launch.enrollment(host, hosted: true)
        func admits(_ state: HostContext.State, _ current: HostPeer.Parent?, _ raw: String?) -> Bool {
            launch.admits(state, hosted: true) { original in
                HostPeer.runnerHost(original, features: raw, current: current)
            }
        }
        let allowed = admits(host, parent, features)
        #if os(macOS)
        let expected = true
        #else
        let expected = false
        #endif
        log.check("MEL12 ordinary runner launch is Mac-only and leaves the standard check closed",
            allowed == expected && !Activation.Launch.standard.admits(host, hosted: true))
        var changed = host
        changed.parent = replacement
        log.check("MEL13 parent loss or PID reuse cannot take over an enrollment",
            !admits(host, nil, features) && !admits(changed, replacement, features))
        changed = host
        changed.features.insert(AssistantDiscovery.computer)
        log.check("MEL14 no feature substitution and no change to terminal launches",
            !admits(changed, parent, features) && !admits(host, parent, nil) &&
            !Activation.Launch.standard.admits(changed, hosted: true) &&
            Activation.Launch.standard.admits(HostContext.State(), hosted: false))
    }

    @MainActor func ownership(_ log: TransportLog, _ context: PhoneRequestContext,
                              _ pin: Activation.Enrollment, _ message: ControlMessage) async throws {
        let receipts = Data("""
        {"devices":[{"key":"\(phone.hex)","pairing":4,"gen":2,"receipts":[
        {"n":7,"mid":"item","carrier":false,"state":"started"}]}]}
        """.utf8)
        try PhonePrivateFile.write(receipts, root.appendingPathComponent(LinkFile.receipts.rawValue))
        let data = try Store.openRoot(root)
        func started(_ caller: PhoneRequestContext, _ number: Int64) -> Bool {
            (try? Activation.Enrollment.started(caller, number: number, in: data)) != nil
        }
        log.check("MEL15 corroborate only the original numbered started receipt",
            started(context, 7) && !started(context, 8) && !started(caller("other"), 7) && !started(caller(pairing: 3), 7))

        let purpose = PhoneDiscovery.Purpose.mainEnrollment(pin)
        let inquiry = try AssistantDiscovery.directoryRequest(id: context.requestID)
        let old = try ControlMessage(content: #"{"t":"state","id":"item","v":1,"sections":{"assistants":{"lines":[]}}}"#)
        var published = false
        let reply = await purpose.reply(to: old) { published = true; return inquiry }
        log.check("MEL16 enrollment cannot prepare or publish a directory and preserves legacy bytes",
            !published && reply == old && !PhoneDiscovery.preparationRequest(message, context) &&
            PhoneDiscovery.validPreparationReply(old, for: inquiry, context: context))
        let gate = SettingsCommitGate()
        guard let token = gate.acquireIfIdle() else { throw Validity.Revoked() }
        let ticket = gate.renameAdmission.ticket()
        let held = gate.tokenHeldByCurrentTask == token && gate.acquireIfIdle() == nil
        await Task { @MainActor in
            gate.closeAdmission(reason: "closed")
            gate.reopenAdmission()
        }.value
        var hint = false
        purpose.finish(becameReady: true, release: { gate.release(token) }, current: { true }, hint: { hint = true })
        log.check("MEL17 writer loss sticks across reopen and enrollment releases without a hint",
            held && !ticket.current && !gate.isHeld && !hint)
    }

    func ledger(_ log: TransportLog, _ context: PhoneRequestContext, _ opened: PhoneOperationGuard,
                _ changed: AssistantOperation) async throws {
        func key(_ op: AssistantOperation) -> PhoneEnrollmentKey {
            .init(caller: phone, pairing: 4, computer: computer, operationID: op.operationID,
                  contents: Data(op.json.encoded().utf8))
        }
        func plan(_ claim: PhoneEnrollmentClaim, revision: Int64 = 3,
                  target: AssistantIdentity? = nil) throws -> Coordinator.Plan {
            try Coordinator.plan(claim, operation: operation, revision: revision, target: target ?? operation.target)
        }
        let original = key(operation)
        let owner = DurablePhoneEnrollmentLedger(operations: opened, context: context)
        let first = try owner.claim(original, current: { true })
        log.check("MEL18 only a fresh claim with exact target and revision can reach owner inspection",
            try plan(first) == .inspectOwner && plan(first, revision: 4) == .stale && plan(first, target: resolved) == .stale)
        let duplicate = DurablePhoneEnrollmentLedger(operations: opened, context: context)
        let pending = try duplicate.claim(original, current: { true })
        log.check("MEL19 an in-flight duplicate cannot issue or take over", (try? plan(pending)) == nil)
        let result = try AssistantOperationResult(for: operation, code: .applied, resolved: resolved, revision: 3)
        try owner.commit(original, result: result, current: { true })
        let again: Void? = try? owner.commit(original, result: result, current: { true })
        log.check("MEL20 the original reservation commits exactly once", again == nil)

        let retry = caller("resubmit")
        let reopened = try await source(retry).reopen(operation)
        let replay = try DurablePhoneEnrollmentLedger(operations: reopened, context: retry).claim(original, current: { true })
        let publicOnly = try plan(replay, revision: 4, target: resolved)
        let request = try operation.request(id: retry.requestID, pairing: 4)
        let reply = try result.reply(to: request)
        log.check("MEL21 after key establishment a fresh submission replays only the public result",
            try publicOnly == .finished(result) && !reply.carriesSecret &&
                AssistantOperationResult(reply: reply, for: request, assistant: computer, pairing: 4) == result)
        let other = try await source(retry).reopen(changed)
        let conflict = try DurablePhoneEnrollmentLedger(operations: other, context: retry).claim(key(changed), current: { true })
        let decision = try Coordinator.plan(conflict, operation: changed, revision: 4, target: resolved)
        log.check("MEL22 same logical id with another body conflicts before stale resolution",
            try decision == .finished(AssistantOperationResult(for: changed, code: .conflict)))

        let stale = try? await source(caller(pairing: 3)).reopen(operation)
        let wiped = try? await source(caller(wipe: 1)).reopen(operation)
        log.check("MEL23 stale pairing and wipe cannot reopen the sealed ledger", stale == nil && wiped == nil)
        let late = try AssistantOperation(operationID: "late", computer: computer, target: resolved,
                                          revision: 4, action: operation.action)
        let live = caller("last")
        let guarded = try await source(live).reopen(late)
        let claimant = DurablePhoneEnrollmentLedger(operations: guarded, context: live)
        guard case .reserved = try claimant.claim(key(late), current: { true }) else { throw Validity.Revoked() }
        await Task { live.validity.revoke() }.value
        let lost: Void? = try? claimant.commit(key(late),
            result: AssistantOperationResult(for: late, code: .applied, revision: 4), current: { true })
        let reader = caller("retry")
        let after = try await source(reader).reopen(late)
        let answer = try DurablePhoneEnrollmentLedger(operations: after, context: reader).claim(key(late), current: { true })
        log.check("MEL24 revocation during a wait blocks commit and leaves no retry authority",
            lost == nil && (try? Coordinator.plan(answer, operation: late, revision: 4, target: resolved)) == nil)

        var record = PhoneMainMembership.Record(version: 1, identity: "AC000002-1234-4567-8123-456789ABCDEF", computer: computer.hex,
            epoch: PhoneLinkEpoch.none, stamp: "settings", active: [phone.hex: 4], exits: [:])
        let admitted = Activation.Enrollment.matchesMembership(record, context: context, computer: computer)
        record.exits["\(phone.hex).4"] = .init(pairing: 4, at: 6, erase: false)
        log.check("MEL25 a recorded removal vetoes even a matching active row",
            admitted && !Activation.Enrollment.matchesMembership(record, context: context, computer: computer))
        let index = root.appendingPathComponent("machine").appendingPathComponent(Store.folder).appendingPathComponent(Store.index)
        try FileManager.default.removeItem(at: index)
        let damaged = try? await source(caller("damaged")).reopen(operation)
        log.check("MEL26 a ready seal cannot repair a missing operation index",
            try damaged == nil && PhonePrivateFile.info(index) == nil)
    }
}
