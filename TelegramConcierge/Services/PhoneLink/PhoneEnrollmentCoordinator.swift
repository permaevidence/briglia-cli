import BrigliaLink
import Foundation

/// The dispatcher's durable ledger must serialize claims by the four
/// identity fields, comparing contents byte-for-byte inside the transaction.
/// A new claim persists an irrevocable started record BEFORE returning.
/// An unfinished record (including after restart) can only be uncertain.
/// Commit replaces just that reservation, after checking current at the
/// commit point. Both calls are local, bounded and synchronous, off actor.
/// Neither call gets a secret or a callback that can issue an offer.
protocol PhoneEnrollmentLedger: Sendable {
    func claim(_ key: PhoneEnrollmentKey, current: () -> Bool) throws -> PhoneEnrollmentClaim
    func commit(_ key: PhoneEnrollmentKey, result: AssistantOperationResult, current: () -> Bool) throws
}

struct PhoneEnrollmentKey: Equatable, Sendable {
    let caller: LinkPublicKey
    let pairing: Int64
    let computer: LinkPublicKey
    let operationID: String
    let contents: Data
}

enum PhoneEnrollmentClaim: Sendable {
    case reserved
    case replay(AssistantOperationResult)
    case conflict
    case uncertain
}

struct PhoneEnrollmentCoordinator: Sendable {
    typealias Socket = PhoneEnrollmentSocket
    typealias Denied = PhonePrivateFile.Unknown
    typealias Current = @Sendable () -> Bool

    enum Failure: Error { case revoked, uncertain }

    let service: PhoneLinkService
    let ledger: any PhoneEnrollmentLedger
    var fixture: (PhoneEnrollmentOwners, PhonePublicIdentity)? = nil

    /// A failed probe is unavailable. Only a successful response can
    /// positively identify an extra with no phone key.
    static func readiness(for member: MachineDirectory.Member, revision: Int64,
                          fixture: PhoneEnrollmentOwners? = nil) async throws -> MachineDirectory.Observation {
        try await Socket.io {
            let owners = try fixture ?? PhoneEnrollmentOwners.live(profile: member.id, generation: member.generation, main: true)
            let pair = try owners.inspect()
            guard pair.revision == revision, owners.generation == member.generation, owners.profile == member.id else {
                throw Denied()
            }
            let reply = try Socket.request(owners, pair: pair, evidence: nil, deadline: Socket.now + 5, current: { true })
            return try MachineDirectory.Observation(identity: AssistantIdentity(id: member.id, generation: member.generation,
                                                                               key: reply.key), state: .unknown)
        }
    }

    /// The public result alone goes to finishEffect. Keep the optional
    /// handoff private to the handler, and call it while the request is live.
    @MainActor
    final class Outcome {
        let result: AssistantOperationResult
        private var handoff: (@MainActor () async -> Bool)?

        fileprivate init(_ result: AssistantOperationResult, handoff: (@MainActor () async -> Bool)? = nil) {
            self.result = result
            self.handoff = handoff
            if handoff != nil {
                // Retaining the public result cannot retain a dead socket.
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.handoff = nil }
            }
        }

        func publishOnce() async -> Bool {
            let action = handoff
            handoff = nil
            guard let action, !Task.isCancelled else { return false }
            return await action()
        }
    }

    private struct Decision: Sendable {
        let result: AssistantOperationResult
        var delivery: Socket.Ticket? = nil
    }

    // Resolve a durable answer before comparing today's directory. Only a
    // new reservation may even attempt the independent owner checks.
    enum Plan: Equatable {
        case finished(AssistantOperationResult)
        case stale
        case inspectOwner
    }

    static func plan(_ claim: PhoneEnrollmentClaim, operation: AssistantOperation,
                     revision: Int64, target: AssistantIdentity) throws -> Plan {
        switch claim {
        case .replay(let result):
            guard result.matches(operation) else { throw Denied() }
            return .finished(result)
        case .conflict: return try .finished(AssistantOperationResult(for: operation, code: .conflict))
        case .uncertain: throw Denied()
        case .reserved:
            return revision == operation.revision && target == operation.target ? .inspectOwner : .stale
        }
    }

    /// The caller supplies the identity (including its optional known key)
    /// and revision of the complete roster. current is a thread-safe,
    /// nonblocking predicate for the original intent, valid through publish.
    @MainActor
    func enroll(context: PhoneRequestContext, operation: AssistantOperation, revision: Int64,
                target: AssistantIdentity, current: @escaping Current) async throws -> Outcome {
        guard !Task.isCancelled, current(), case .enroll = operation.action,
              let (main, connection, route, clock) = service.enrollmentSource(operation, context: context) else { throw Failure.revoked }
        let cancel = PhoneRequestValidity()
        let live: Current = { cancel.isValid && context.validity.isValid && connection.isValid && route.isValid && current() }
        let deadline = Socket.now + 5
        let decision: Decision
        do {
            decision = try await withTaskCancellationHandler(operation: {
                try await Socket.io {
                    try self.decide(main: main, clock: clock, operation: operation, context: context, revision: revision,
                                    target: target, deadline: deadline, current: live)
                }
            }, onCancel: { cancel.revoke() })
        } catch {
            throw live() ? Failure.uncertain : Failure.revoked
        }
        guard live(), !Task.isCancelled, service.enrollmentSource(operation, context: context) != nil else { throw Failure.revoked }
        guard let delivery = decision.delivery else { return Outcome(decision.result) }
        let result = decision.result
        return Outcome(result) { [weak service] in
            guard let service, live(), Socket.now < deadline, service.enrollmentSource(operation, context: context) != nil
            else { return false }
            return await withTaskCancellationHandler(operation: {
                guard let offer = try? await Socket.io({ try delivery.receive(clock) }),
                      live(), !Task.isCancelled, Socket.now < deadline,
                      service.enrollmentSource(operation, context: context) != nil else { return false }
                let permission = PhonePermission(check: { live() && delivery.valid(clock) && live() })
                return await service.handOffEnrollment(offer, result: result, operation: operation, context: context, permission: permission)
            }, onCancel: { cancel.revoke() })
        }
    }

    private func decide(main: PhoneMainMembership, clock: PhoneLinkClock, operation: AssistantOperation,
                        context: PhoneRequestContext, revision: Int64, target: AssistantIdentity,
                        deadline: TimeInterval, current: @escaping Current) throws -> Decision {
        let key = PhoneEnrollmentKey(caller: context.device, pairing: context.pairingGeneration, computer: operation.computer,
                                     operationID: operation.operationID, contents: Data(operation.json.encoded().utf8))
        let (intent, claim): (PhoneEnrollmentIntent, PhoneEnrollmentClaim) = try AssistantChanges.wait(seconds: 2) {
            try PhoneEnrollmentIntent.authenticated(
                main, computer: key.computer, phone: key.caller, pairing: key.pairing, wipe: context.wipeGeneration, local: true
            ) { record in
                guard current(), Socket.now < deadline else { throw Denied() }
                let intent = try PhoneEnrollmentIntent(operation: operation, phone: key.caller, pairing: key.pairing,
                                                       wipe: context.wipeGeneration, journal: record.identity)
                return try (intent, ledger.claim(key, current: current))
            }
        }
        guard current() else { throw Denied() }
        let decision: Decision
        switch try Self.plan(claim, operation: operation, revision: revision, target: target) {
        case .finished(let result): return Decision(result: result)
        case .stale:
            decision = try Decision(result: AssistantOperationResult(for: operation, code: .stale))
        case .inspectOwner:
            // Until the commit below the secret stays in the other program.
            // So a try that met a file in use is simply made again.
            let until = min(Socket.now + 3, deadline - 1)
            func made() throws -> Decision {
                let owners = try fixture?.0 ?? PhoneEnrollmentOwners.live(profile: target.id, generation: target.generation, main: true)
                let pair = try owners.inspect()
                guard main.root.path == owners.main.data.path, main.registry.path == owners.registry.path,
                      intent.matches(owners, pair), current() else { throw Denied() }
                let evidence = PhoneEnrollmentEvidence(owners: owners, pair: pair, intent: intent,
                                                        extraIdentity: fixture?.1 ?? .stored(in: owners.extra.config), main: main)
                let reply = try Socket.request(owners, pair: pair, evidence: evidence, deadline: deadline, current: current)
                guard let ticket = reply.ticket, reply.key == ticket.key, current() else { throw Denied() }
                // The same checks have just passed in the request.
                guard ticket.valid(clock) else { throw Denied(busy: true) }
                let association = try intent.resolve(ticket.key)
                let result = try AssistantOperationResult(for: operation, code: .applied, resolved: association.target, revision: revision)
                return Decision(result: result, delivery: ticket)
            }
            var wasBusy = false
            func answer() throws -> Decision {
                while true {
                    do { return try made() } catch {
                        let passing = AssistantChanges.passing(error)
                        wasBusy = wasBusy || passing
                        guard passing, current(), Socket.now < until else {
                            return try Decision(result: AssistantOperationResult(for: operation, code: wasBusy ? .busy : .unavailable))
                        }
                    }
                    usleep(100_000)
                }
            }
            decision = try answer()
        }

        // "Busy" is told but not kept: 0.2.86 couldn't read it after going
        // back. The same request sent again gets "unavailable".
        let kept = try decision.result.code == .busy ? AssistantOperationResult(for: operation, code: .unavailable) : decision.result
        // No retransmission on error, including an ambiguous commit. A
        // subsequent claim can recover the public result or uncertainty.
        // Only a file in use before it is waited for.
        func commit(_ allowed: () -> Bool) throws {
            do { try ledger.commit(key, result: kept, current: allowed) }
            catch { throw AssistantChanges.passing(error) ? error : Failure.uncertain }
        }
        try AssistantChanges.wait(seconds: 1) {
            try intent.authorized(main, local: true) {
                if let delivery = decision.delivery {
                    let registry = try PhonePrivateFile.lock(AssistantRegistry.Paths(root: main.registry).lock)
                    defer { registry.release() }
                    try delivery.withCommitCheck(clock, registry: registry) { valid in
                        func allowed() -> Bool { current() && valid() && current() }
                        guard allowed() else { throw Denied() }
                        try commit(allowed)
                    }
                } else {
                    guard current() else { throw Denied() }
                    try commit(current)
                }
            }
        }
        return decision
    }
}
