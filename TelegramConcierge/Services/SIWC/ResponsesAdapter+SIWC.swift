import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The SIWC branch of the Responses adapter (§4.1, §4.2, §3.7). Reached only
/// for contexts whose credential source is SIWC (`context.siwc`) or whose
/// SIWC capture failed (`siwcFailure`); every other context keeps the legacy
/// code path byte for byte.
extension ResponsesAdapter {
    var isSIWC: Bool { context.siwc != nil || context.siwcFailure != nil }

    /// The SIWC cache key / `session_id` (§4.2 Headers, D18): the operation's
    /// existing affinity lane, scoped to the registration's identity; stable
    /// through rounds, retries, forced finals and compaction of the operation.
    static func siwcSessionId(_ source: SIWCCredentialSource, lane: AffinityLane) throws -> String {
        SessionAffinity.wireId(state: try SessionAffinity.loadState(), apiKey: source.affinityKey, lane: lane)
    }

    func siwcRequest(input: [JSONValue], tools: [ToolDefinition]?) throws -> URLRequest {
        if let failure = context.siwcFailure { throw SIWCError(.signInRequired, failure) }
        guard let source = context.siwc else { throw SIWCError(.signInRequired, SIWCError.signInMessage) }
        if let error = context.configurationError { throw ResponsesFailure.malformed(error) }
        var body: [String: JSONValue] = [
            "model": .string(context.model), "input": .array(input), "store": .bool(false), "stream": .bool(true),
            "include": .array([.string("reasoning.encrypted_content")])
        ]
        if let effort = context.reasoningEffort ?? context.reasoning?.effort {
            guard Self.allowedEfforts(model: context.model).contains(effort) else {
                throw ResponsesFailure.unsupported("reasoning effort \(effort) for \(context.model); use /effort off or a supported value")
            }
            body["reasoning"] = .object(["effort": .string(effort)])
        }
        if let tools {
            guard Set(tools.map { $0.function.name }).count == tools.count else {
                throw ResponsesFailure.malformed("duplicate exposed tool name")
            }
            body["tools"] = .array(try tools.map { tool in
                // GPT_APPLY_PATCH_PLAN §5.2 (stage 3, probe P2): the freeform
                // grammar tool in apply_patch's slot; SIWCBody wraps it into
                // the `briglia` namespace with every other tool.
                if context.editing.form == .freeform, tool.function.name == "apply_patch" { return GPTFreeform.customToolEntry() }
                let parameters = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(tool.function.parameters))
                return .object(["type": .string("function"), "name": .string(tool.function.name),
                    "description": .string(MarkerNeutralizer.escape(tool.function.description)),
                    "parameters": Self.siwcFilterSchema(parameters), "strict": .bool(false)])
            })
        }
        let sessionId = try Self.siwcSessionId(source, lane: context.lane)
        body["prompt_cache_key"] = .string(sessionId)
        body = try SIWCBody.normalize(body, typedPrompt: typedPrompt)
        try SIWCBody.check(body)
        var request = URLRequest(url: URL(string: SIWCEndpoint.responsesURL)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(sessionId, forHTTPHeaderField: "session_id")
        try SessionAffinity.decorate(&request, apiKey: source.affinityKey, lane: context.lane)
        request.timeoutInterval = ModelSilenceTimeout.requestTimeout(customEndpoint: context.usingCustomEndpoint)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        request.httpBody = try encoder.encode(JSONValue.object(body))
        guard request.httpBody!.count <= ResponsesLimits.roundBytes else { throw ResponsesFailure.overflow }
        try SIWCBody.checkDestination(request)
        return request
    }

    static func siwcFilterSchema(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let s): return .string(MarkerNeutralizer.escape(s))
        case .object(let o): return .object(o.mapValues(siwcFilterSchema))
        case .array(let a): return .array(a.map(siwcFilterSchema))
        default: return value
        }
    }

    /// Selftest seam: replaces the network send for SIWC (request in, SSE
    /// assembled terminal bytes out). Development builds only.
    nonisolated(unsafe) static var siwcSendOverride: ((URLRequest) async throws -> Data)?

    /// The pre-send gate, before EVERY send and retry: this process's fence and
    /// epoch, the durable generation and usability, the exact destination.
    static func siwcPreSend(_ source: SIWCCredentialSource, request: URLRequest) throws {
        try SIWCFence.shared.check(source.fenceKey, capturedEpoch: source.epoch)
        try source.store.validate(clientId: source.clientId, generation: source.generation)
        try SIWCBody.checkDestination(request)
    }

    /// One fenced, registered transport send. A sign-out cancels it; its
    /// partial output is never delivered.
    static func siwcTransportSend(_ source: SIWCCredentialSource, request: URLRequest, context: ProviderExecutionContext?,
                                  overallTimeout: TimeInterval, connectTimeout: TimeInterval?, idleTimeout: TimeInterval?,
                                  transport: ResponsesHTTPTransport) async throws -> Data {
        let override = adaCLIVersion.hasSuffix("-dev") ? siwcSendOverride : nil
        return try await SIWCFence.shared.runRegistered(source.fenceKey, epoch: source.epoch) {
            if let override { return try await override(request) }
            return try await transport.send(request, overallTimeout: overallTimeout, connectTimeout: connectTimeout,
                                            idleTimeout: idleTimeout, subscription: false, siwc: true)
        }
    }

    /// The login for the next send, renewed first when it is due or when the
    /// provider just refused it (`rejectedAccess`).
    static func siwcLogin(_ source: SIWCCredentialSource, request: URLRequest, rejectedAccess: String?,
                          budget: SendBudget?) async throws -> SIWCTokens {
        try siwcPreSend(source, request: request)
        return try await source.store.credential(clientId: source.clientId, generation: source.generation, rejectedAccess: rejectedAccess,
                                                 refresh: siwcRefresher(source, budget: budget))
    }

    static func siwcRefresher(_ source: SIWCCredentialSource, budget: SendBudget?) -> (String) async throws -> SIWCRefreshed {
        let scopes = (try? source.store.readTokens()?.record(source.clientId)?.tokens?.scopes) ?? nil
        let refresh = SIWCSignIn.refresher(auth: SIWCAuthClient(), clientId: source.clientId,
                                           previousScopes: scopes ?? SIWCEndpoint.fullScopes)
        guard let budget else { return refresh }
        return { token in try budget.consume(); return try await refresh(token) }
    }

    func siwcSend(input: [JSONValue], tools: [ToolDefinition]?, receipt: PreparedRequestReceipt) async throws -> LLMResponse {
        defer { if Task.isCancelled { context.responsesTurn.close() } }
        var request = try siwcRequest(input: input, tools: tools)
        guard let source = context.siwc else { throw SIWCError(.signInRequired, SIWCError.signInMessage) }
        CacheDiagnostics.observe(context: context, protocolName: "responses", body: request.httpBody, tailCount: diagnosticsTailCount,
                                 ambientRole: diagnosticsAmbientRole)
        try WireInterceptForTesting.check("responses", request.httpBody)
        let allowed = Set((tools ?? []).map { $0.function.name })
        var usedAccess: String?, rejectedAccess: String?
        var didRefreshAfter401 = false
        var attempt = 0, dispatch = 0, silenceTimeouts = 0
        var networkWait = networkWait
        // Plan state (§5.1): the gate before every send and retry; the
        // classified answer is recorded with the episode it started under.
        var planTicket: SIWCPlanState.Ticket?
        // What became of this request's last send, for the gate below.
        var lastSend: (failure: Error, episode: Int)?
        while attempt < 4 {
            try Task.checkCancellation()
            var sent = false
            do {
                try context.sendBudget?.requireCapacity()
                // A refused token is renewed BEFORE the plan gate: a renewal is
                // no model send, and a paused plan that refuses the second send
                // must not leave the refused token in use for the next turn.
                var renewed: SIWCTokens?
                if let refused = rejectedAccess {
                    renewed = try await Self.siwcLogin(source, request: request, rejectedAccess: refused, budget: context.authBudget)
                    rejectedAccess = nil
                }
                planTicket = nil
                do { planTicket = try SIWCPlanState.admitCurrent(source) } catch {
                    // A paused plan allows one send, and this request used it:
                    // say what became of it, not that nothing was sent. A pause
                    // that began since then speaks for itself.
                    if let lastSend, SIWCPlanState.entry(source.store, clientId: source.clientId)?.episode == lastSend.episode { throw lastSend.failure }
                    throw error
                }
                let tokens: SIWCTokens
                if let renewed { tokens = renewed } else {
                    tokens = try await Self.siwcLogin(source, request: request, rejectedAccess: nil, budget: context.authBudget)
                }
                try Task.checkCancellation()
                try Self.siwcPreSend(source, request: request)
                request.setValue("Bearer " + tokens.access, forHTTPHeaderField: "Authorization")
                usedAccess = tokens.access
                try context.sendBudget?.consume()
                sent = true
                dispatch += 1
                let transport = ResponsesHTTPTransport(routingContext: context)
                let usage = ResponsesUsageStore()
                let started = ProcessInfo.processInfo.systemUptime
                let ticket: ResponsesUsageStore.Ticket?
                do { ticket = try usage.begin(context: context, requestID: receipt.requestID, attempt: dispatch, sentRoutingState: false) }
                catch { ticket = nil; ResponsesUsageStore.warn() }
                var counts = ResponsesUsageCounts()
                var completed = false
                defer {
                    if let ticket {
                        do { try usage.finish(ticket, outcome: completed ? .completed : (Task.isCancelled ? .cancelled : .failed),
                            status: transport.usageStatus, durationMs: Int((ProcessInfo.processInfo.systemUptime - started) * 1000),
                            counts: counts, receivedRoutingState: false) }
                        catch { ResponsesUsageStore.warn() }
                    }
                }
                let bytes = try await Self.siwcTransportSend(source, request: request, context: context,
                    overallTimeout: request.timeoutInterval, connectTimeout: Self.hostedIdleTimeout(request),
                    idleTimeout: Self.hostedIdleTimeout(request), transport: transport)
                counts = ResponsesUsageCounts.parse(bytes)
                try Task.checkCancellation()
                // A sign-out that landed while the stream ran: nothing delivered.
                try SIWCFence.shared.check(source.fenceKey, capturedEpoch: source.epoch)
                let round = try Self.decodeRound(bytes, request: request, context: context, receipt: receipt, allowed: allowed,
                                                 requiredNamespace: SIWCEndpoint.namespace, streamedOutput: transport.streamedOutput)
                completed = true
                SIWCPlanState.observe(planTicket, .success)
                if !round.calls.isEmpty {
                    var assistant = AssistantToolCallMessage(content: round.text, toolCalls: round.calls, producedByModel: context.provenance)
                    assistant.responsesReplay = round.metadata.envelope
                    assistant.responsesReceipt = receipt
                    return .toolCalls(assistantMessage: assistant, calls: round.calls,
                        promptTokens: round.inputTokens, completionTokens: round.outputTokens, spendUSD: nil)
                }
                return .text(round.text ?? "", reasoning: nil, reasoningDetails: nil,
                    promptTokens: round.inputTokens, completionTokens: round.outputTokens, spendUSD: nil, responses: round.metadata)
            } catch {
                try Task.checkCancellation()
                if let failure = error as? SIWCError { SIWCPlanState.observe(planTicket, .failure(failure)) }
                // Before the send, only a renewal that certainly never left this
                // computer is tried again. The store allows ONE recovery after
                // an unknown outcome, and that belongs to a later request.
                guard sent || SIWCStore.disposition(error) == .notSent else { throw error }
                if sent { lastSend = nil }
                if case ResponsesFailure.http(401, _) = error {
                    guard !didRefreshAfter401 else {
                        try await source.store.requireLogin(source.clientId, generation: source.generation, rejectedAccess: usedAccess)
                        let failure = SIWCError(.signInRequired, SubscriptionSharing.decorateRevocation(SIWCError.signInMessage))
                        SIWCPlanState.observe(planTicket, .failure(failure))
                        throw failure
                    }
                    // The next pass renews, so an outage there is retried too.
                    didRefreshAfter401 = true
                    rejectedAccess = usedAccess
                    if let planTicket { lastSend = (SIWCError(.transient, SIWCError.renewedMessage), planTicket.episode) }
                    continue
                }
                if context.adapterRetries == .standard,
                   try await networkWait?.waited(after: error, provider: context.providerLabel, model: context.model) == true { continue }
                var delay = Double(1 << attempt)
                let retry: Bool
                if let failure = error as? SIWCError {
                    retry = failure.kind == .transient
                } else if case ResponsesFailure.http(let code, let after) = error {
                    retry = [408, 409, 429, 500, 502, 503, 504].contains(code)
                    if let after { delay = after }
                } else { retry = ModelRetry.isTransport(error) }
                if let limit = context.silenceTimeoutRetryLimit, ModelSilenceTimeout.isSilence(error) {
                    silenceTimeouts += 1
                    if silenceTimeouts > limit || !(attempt < 3 && context.adapterRetries == .standard) {
                        throw ModelSilenceTimeout.exhausted(error, attempts: silenceTimeouts, timeout: Self.hostedIdleTimeout(request) ?? request.timeoutInterval)
                    }
                }
                guard retry, attempt < 3, context.adapterRetries == .standard else { throw error }
                if sent, let planTicket { lastSend = (error, planTicket.episode) }
                Self.noteRetry(error, context: context, attempt: attempt, delay: delay)
                try await Task.sleep(nanoseconds: UInt64(min(30, max(0, delay)) * 1_000_000_000))
                attempt += 1
            }
        }
        throw ResponsesFailure.disconnected
    }
}

/// `GET /v1/models` with the SIWC token (§5 Models): the live list, by
/// `display_name`, server order, `visibility: "list"` only; cached per
/// registration for an hour and refreshed on demand.
enum SIWCModels {
    struct Model: Equatable { let slug: String; let displayName: String }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: (at: Date, models: [Model])] = [:]
    nonisolated(unsafe) static var fetchOverride: ((URLRequest) async throws -> (Data, Int))?

    static func resetForTests() { lock.lock(); cache = [:]; lock.unlock(); fetchOverride = nil }

    static func parse(_ data: Data) throws -> [Model] {
        guard data.count <= 1 << 20, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw SIWCError(.local, "ChatGPT's model list was malformed.")
        }
        let entries = (object["models"] as? [Any]) ?? (object["data"] as? [Any]) ?? []
        return entries.compactMap { $0 as? [String: Any] }.compactMap { entry in
            guard let slug = (entry["slug"] as? String) ?? (entry["id"] as? String), !slug.isEmpty, slug.utf8.count < 128 else { return nil }
            if let visibility = entry["visibility"] as? String, visibility != "list" { return nil }
            return Model(slug: slug, displayName: (entry["display_name"] as? String) ?? slug)
        }
    }

    static func cached(_ source: SIWCCredentialSource, maxAge: TimeInterval = 3600) -> [Model]? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = cache[source.fenceKey], Date().timeIntervalSince(entry.at) < maxAge else { return nil }
        return entry.models
    }

    /// The login for the list could not be had; the list was not asked for.
    private struct LoginFailure: Error { let error: Error }

    static func fetch(_ source: SIWCCredentialSource) async throws -> [Model] {
        do { return try await load(source) } catch let failure as LoginFailure { throw failure.error }
    }

    private static func load(_ source: SIWCCredentialSource) async throws -> [Model] {
        var request = URLRequest(url: URL(string: SIWCEndpoint.modelsURL)!)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        try SessionAffinity.decorate(&request, apiKey: source.affinityKey, lane: .probe(UUID()))
        request.timeoutInterval = 30
        // The model list is a background send for the plan-state gate.
        let planTicket = try SIWCPlanState.admit(source, userTurn: false)
        try ResponsesAdapter.siwcPreSend(source, request: request)
        let tokens: SIWCTokens
        do {
            tokens = try await source.store.credential(clientId: source.clientId, generation: source.generation,
                                                       refresh: ResponsesAdapter.siwcRefresher(source, budget: nil))
        } catch {
            if let failure = error as? SIWCError { SIWCPlanState.observe(planTicket, .failure(failure)) }
            throw LoginFailure(error: error)
        }
        try ResponsesAdapter.siwcPreSend(source, request: request)
        request.setValue("Bearer " + tokens.access, forHTTPHeaderField: "Authorization")
        let override = adaCLIVersion.hasSuffix("-dev") ? fetchOverride : nil
        let pending = request
        // Registered like every SIWC send (R4): a sign-out cancels it and a
        // late reply is never cached or returned.
        let (data, status): (Data, Int) = try await SIWCFence.shared.runRegistered(source.fenceKey, epoch: source.epoch) {
            if let override { return try await override(pending) }
            let reply = try await SubscriptionAuthHTTP(deadline: 30).perform(pending)
            return (reply.0, reply.1)
        }
        guard status == 200 else {
            let failure = SIWCErrors.classify(status: status, body: data) ?? SIWCError(.transient, "ChatGPT's model list is unavailable (HTTP \(status)).")
            SIWCPlanState.observe(planTicket, .failure(failure))
            throw failure
        }
        let models = try parse(data)
        SIWCPlanState.observe(planTicket, .success)
        try SIWCFence.shared.check(source.fenceKey, capturedEpoch: source.epoch)
        lock.lock(); cache[source.fenceKey] = (Date(), models); lock.unlock()
        return models
    }

    /// Lanes that follow the ChatGPT provider (extractor, `web_fetch`, OCR):
    /// a model the plan does not list stops the lane (no fallback, §4.4).
    /// Unknown (list unavailable) lets the request decide.
    static func requireListed(_ model: String, source: SIWCCredentialSource) async throws {
        let models: [Model]
        if let cached = cached(source) { models = cached }
        else {
            do { models = try await load(source) }
            catch let failure as LoginFailure {
                // As in `siwcSend`: a renewal with an unknown outcome ends the
                // request, or its own renewal would use up the one recovery at
                // once. One that never left this computer is tried again there.
                guard SIWCStore.disposition(failure.error) == .notSent || (failure.error as? SIWCError)?.kind == .busy else { throw failure.error }
                return
            }
            catch let error as SIWCError where error.kind != .transient && error.kind != .local && error.kind != .busy {
                throw error   // definitive: sign-out, sign-in, eligibility, limit, kill switch
            } catch { return } // catalogue temporarily unavailable: the request decides
        }
        guard models.contains(where: { $0.slug == model }) else {
            throw SIWCError(.unsupported, "Model \(model) is not available on your ChatGPT plan. Nothing was retried and no paid path was used.")
        }
    }
}
