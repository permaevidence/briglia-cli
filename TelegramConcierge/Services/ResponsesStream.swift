import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Incremental byte framing: UTF-8 is decoded only after a complete SSE record.
/// A bounded completed snapshot is authoritative; the subscription transport
/// can assemble it from item-done records committed by a successful terminal.
/// Deltas are checked against it and never exposed for execution.
struct ResponsesStreamAssembler {
    var subscription = false
    /// SIWC route (§4.2/§5): its own error codes, checked before the legacy ones.
    var siwc = false
    private var line = Data(), record = Data()
    private var total = 0
    private var responseID: String?
    private var terminal: Data?
    private var items: [Int: String] = [:]
    private var completedItems: [Int: JSONValue] = [:]
    private var arguments: [String: String] = [:]
    private var texts: [String: [Int: String]] = [:]
    private var sequences: [Int: String] = [:]
    private var records = 0
    /// True once the stream announced any output item or delta (text,
    /// refusal or arguments). The §5.6 streamed-refusal rule requires a
    /// terminal answer with no output at all (GPT_APPLY_PATCH_PLAN stage 3).
    private(set) var sawOutput = false

    mutating func append(_ bytes: Data) throws {
        total += bytes.count
        guard total <= ResponsesLimits.roundBytes else { throw ResponsesFailure.overflow }
        for byte in bytes {
            if byte == 10 {
                if line.last == 13 { line.removeLast() }
                try consumeLine(); line.removeAll(keepingCapacity: true)
            } else {
                line.append(byte)
                guard line.count + record.count <= ResponsesLimits.recordBytes else { throw ResponsesFailure.overflow }
            }
        }
    }

    mutating func finish() throws -> Data {
        // An unterminated SSE record is a truncated stream, including a partial
        // record after a terminal event. HTTP EOF is never a terminal event.
        guard line.isEmpty, record.isEmpty, let terminal else { throw ResponsesFailure.disconnected }
        return terminal
    }

    private mutating func consumeLine() throws {
        if line.isEmpty {
            if !record.isEmpty { try consumeRecord(); record.removeAll(keepingCapacity: true) }
            return
        }
        if line.starts(with: Data("data:".utf8)) {
            var value = line.dropFirst(5)
            if value.first == 32 { value = value.dropFirst() }
            if !record.isEmpty { record.append(10) }
            record.append(contentsOf: value)
        }
    }

    private mutating func consumeRecord() throws {
        records += 1
        guard records <= 100_000 else { throw ResponsesFailure.overflow }
        if record == Data("[DONE]".utf8) {
            guard terminal != nil else { throw ResponsesFailure.disconnected }; return
        }
        guard let event = try JSONDecoder().decode(JSONValue.self, from: record).responsesObject,
              let rawType = event["type"]?.responsesString else { throw ResponsesFailure.malformed("SSE event") }
        if let sequence = event["sequence_number"]?.responsesInt {
            let fingerprint = ResponsesReplayEnvelope.hash(record)
            if let seen = sequences[sequence] {
                guard seen == fingerprint else { throw ResponsesFailure.malformed("conflicting duplicate SSE event") }
                return
            }
            sequences[sequence] = fingerprint
        }
        let type = subscription && rawType == "response.done" ? "response.completed" : rawType
        // Informational events may evolve independently of output item types.
        // Only the validated terminal snapshot supplies executable work.
        if type == "ping" || type == "keepalive" { return }
        let semanticEvents: Set<String> = [
            "response.created", "response.in_progress", "response.output_item.added", "response.output_item.done",
            "response.function_call_arguments.delta", "response.output_text.delta", "response.refusal.delta",
            "response.completed", "response.failed", "response.incomplete", "error"
        ]
        // Any output-bearing informational event (custom-tool input, reasoning
        // and content-part deltas…) also counts as output for the streamed
        // refusal rule; conservative: more output, fewer classifications.
        if type.hasSuffix(".delta") || type.hasPrefix("response.output_") || type.hasPrefix("response.content_part")
            || type.hasPrefix("response.reasoning") || type.hasPrefix("response.custom_tool_call") { sawOutput = true }
        guard semanticEvents.contains(type) else { return }
        if type == "error" {
            if siwc, let failure = SIWCErrors.streamed(event) { throw failure }
            if subscription, let usage = SubscriptionEndpoint.streamedUsageError(event) { throw usage }
            throw ResponsesFailure.failed(event["code"]?.responsesString ?? "stream error")
        }
        guard terminal == nil else { throw ResponsesFailure.malformed("semantic event after terminal response") }
        switch type {
        case "response.created", "response.in_progress":
            guard let id = event["response"]?.responsesObject?["id"]?.responsesString else {
                throw ResponsesFailure.malformed("stream response identity")
            }
            try identify(id)
        case "response.output_item.added", "response.output_item.done":
            sawOutput = true
            guard let index = event["output_index"]?.responsesInt, index >= 0, index < ResponsesLimits.items,
                  let id = event["item"]?.responsesObject?["id"]?.responsesString else {
                throw ResponsesFailure.malformed("stream item identity")
            }
            if let old = items[index], old != id { throw ResponsesFailure.malformed("changed stream item identity") }
            if items.contains(where: { $0.key != index && $0.value == id }) { throw ResponsesFailure.malformed("duplicate stream item") }
            items[index] = id
            if subscription && type == "response.output_item.done", let item = event["item"] {
                if let previous = completedItems[index], try !sameItem(previous, item) {
                    throw ResponsesFailure.malformed("conflicting completed stream item")
                }
                completedItems[index] = item
            }
        case "response.function_call_arguments.delta":
            sawOutput = true
            let (id, delta) = try deltaFields(event)
            arguments[id, default: ""] += delta
            guard arguments[id]!.utf8.count <= ResponsesLimits.argumentBytes else { throw ResponsesFailure.overflow }
        case "response.output_text.delta", "response.refusal.delta":
            sawOutput = true
            let (id, delta) = try deltaFields(event)
            guard let index = event["content_index"]?.responsesInt, index < ResponsesLimits.items else {
                throw ResponsesFailure.malformed("stream content index")
            }
            texts[id, default: [:]][index, default: ""] += delta
        case "response.completed", "response.failed", "response.incomplete":
            guard var response = event["response"]?.responsesObject,
                  let id = response["id"]?.responsesString,
                  response["status"]?.responsesString == String(type.dropFirst("response.".count)) else {
                throw ResponsesFailure.malformed("terminal event/status mismatch")
            }
            try identify(id)
            // A usage limit reported as a failed terminal response is the
            // same typed error as the HTTP 429 body (never retried, no API
            // fallback), for the raw web transport and the adapter alike.
            if siwc && type == "response.failed", let failure = SIWCErrors.streamed(event) { throw failure }
            if subscription && type == "response.failed", let usage = SubscriptionEndpoint.streamedUsageError(event) {
                throw usage
            }
            if type == "response.completed" {
                if subscription { try completeSubscriptionOutput(&response) }
                try reconcile(response)
            }
            terminal = try JSONEncoder().encode(JSONValue.object(response))
        case "error": throw ResponsesFailure.failed(event["code"]?.responsesString ?? "stream error")
        case "response.content_part.added", "response.content_part.done",
             "response.output_text.done", "response.refusal.done",
             "response.function_call_arguments.done", "response.reasoning_summary_part.added",
             "response.reasoning_summary_part.done", "response.reasoning_summary_text.delta",
             "response.reasoning_summary_text.done", "response.reasoning_text.delta", "response.reasoning_text.done":
            break // The terminal snapshot supplies the complete, validated item.
        default:
            break // Informational events never provide executable output.
        }
    }

    private mutating func identify(_ id: String) throws {
        guard !id.isEmpty, responseID == nil || responseID == id else { throw ResponsesFailure.malformed("mixed response identities") }
        responseID = id
    }

    private func sameItem(_ lhs: JSONValue, _ rhs: JSONValue) throws -> Bool {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return try encoder.encode(lhs) == encoder.encode(rhs)
    }

    /// The subscription endpoint can finish with output: [] after delivering
    /// complete output_item.done records. Commit those records only on a
    /// successful terminal event, never from deltas or an interrupted stream.
    /// The ordinary API's authoritative terminal snapshot contract is unchanged.
    private func completeSubscriptionOutput(_ response: inout [String: JSONValue]) throws {
        guard let output = response["output"]?.responsesArray else {
            throw ResponsesFailure.malformed("subscription terminal output")
        }
        if output.isEmpty && !items.isEmpty {
            guard completedItems.count == items.count,
                  Set(completedItems.keys) == Set(0..<items.count) else {
                throw ResponsesFailure.malformed("subscription stream omitted completed items")
            }
            response["output"] = .array((0..<items.count).map { completedItems[$0]! })
        }
        let committed = response["output"]!.responsesArray!
        for (index, item) in completedItems {
            guard index < committed.count, try sameItem(item, committed[index]) else {
                throw ResponsesFailure.malformed("subscription terminal disagrees with completed item")
            }
        }
    }

    private func deltaFields(_ event: [String: JSONValue]) throws -> (String, String) {
        guard let id = event["item_id"]?.responsesString, !id.isEmpty,
              let delta = event["delta"]?.responsesString else { throw ResponsesFailure.malformed("stream delta") }
        return (id, delta)
    }

    private func reconcile(_ response: [String: JSONValue]) throws {
        guard let output = response["output"]?.responsesArray, output.count <= ResponsesLimits.items else {
            throw ResponsesFailure.malformed("terminal output")
        }
        var found = Set<String>()
        for (index, value) in output.enumerated() {
            guard let item = value.responsesObject, let id = item["id"]?.responsesString else {
                throw ResponsesFailure.malformed("terminal item identity")
            }
            found.insert(id)
            if let expected = items[index], expected != id { throw ResponsesFailure.malformed("terminal item ordering") }
            if let delta = arguments[id], item["arguments"]?.responsesString != delta {
                throw ResponsesFailure.malformed("terminal arguments disagree with deltas")
            }
            if let deltas = texts[id] {
                guard let content = item["content"]?.responsesArray else { throw ResponsesFailure.malformed("terminal text missing") }
                for (position, delta) in deltas {
                    guard position < content.count, let part = content[position].responsesObject,
                          (part["text"]?.responsesString ?? part["refusal"]?.responsesString) == delta else {
                        throw ResponsesFailure.malformed("terminal text disagrees with deltas")
                    }
                }
            }
        }
        guard Set(items.values).isSubset(of: found), Set(arguments.keys).isSubset(of: found),
              Set(texts.keys).isSubset(of: found) else { throw ResponsesFailure.malformed("terminal snapshot omitted streamed items") }
    }
}

/// URLSessionDataDelegate works on both Foundation and FoundationNetworking.
/// All parser/task/continuation state is serialized under the lock, including
/// cancellation before start and late callbacks. Credentials never follow redirects.
final class ResponsesHTTPTransport: NSObject, URLSessionDataDelegate, RoutedDataTaskDelegate, @unchecked Sendable {
    let refusesRedirects = true
    private let lock = NSLock()
    private let routingContext: ProviderExecutionContext?
    init(routingContext: ProviderExecutionContext? = nil) {
        self.routingContext = routingContext
        super.init()
    }
    var usageStatus: Int? {
        lock.lock(); defer { lock.unlock() }; return response?.statusCode
    }
    var receivedRoutingState: Bool {
        lock.lock(); defer { lock.unlock() }; return receivedState
    }
    /// Phone polish §4: a failed attempt's bounded error body (4 KB) and its
    /// Retry-After without a cap, for the patient attempt's quota and delay
    /// decisions. Nil after a success.
    var failureDetail: (body: Data, rawRetryAfter: TimeInterval?)? {
        lock.lock(); defer { lock.unlock() }; return detail
    }
    private var detail: (body: Data, rawRetryAfter: TimeInterval?)?
    private var receivedState = false
    private var continuation: CheckedContinuation<Data, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var completed = false
    private var response: HTTPURLResponse?
    private var streamed = false
    private var data = Data()
    /// The serialized request, kept only to tell whether a 400 answered a
    /// request that carried an image (ProviderImageRejection).
    private var requestBody: Data?
    private var assembler = ResponsesStreamAssembler()
    /// Whether this attempt's stream carried any output item or delta (the
    /// §5.6 streamed-refusal rule needs "none"). False for a non-streamed body.
    var streamedOutput: Bool { lock.lock(); defer { lock.unlock() }; return streamed && assembler.sawOutput }
    private var overallTimer: DispatchWorkItem?
    private var phaseTimer: DispatchWorkItem?
    private var phaseGeneration: UInt64 = 0
    private var idleTimeout: TimeInterval = 360
    /// Uptime at which the current connect/idle clock expires (labelling
    /// only: tells whether an overall expiry also ended on silence).
    private var phaseDeadlineUptime: TimeInterval = 0

    /// Development-build seam (selftests only, WEB_OFFLINE_HANG R1): schedules
    /// the explicit overall timer this much LATER than its clock, so
    /// URLSession's own resource expiry (configured to the same value) wins
    /// the race deterministically. No clock duration changes; ignored in
    /// release builds.
    nonisolated(unsafe) static var overallTimerDelayForTesting: TimeInterval?
    private static var overallTimerDelay: TimeInterval {
        guard adaCLIVersion.hasSuffix("-dev"), let delay = overallTimerDelayForTesting else { return 0 }
        return delay
    }

    /// Labels a timeout this transport completes with (caller holds the lock,
    /// inside the completion decision): `ModelSilenceTimeout.silenceKey` is
    /// true only when this attempt's connect/idle clock had expired, i.e. no
    /// byte for the whole silence window. Covers the overall timer and
    /// URLSession's completion errors (its request clock, or its resource
    /// clock firing during an active stream); a connect/idle timer's own
    /// error is already labelled true. Other userInfo (description,
    /// underlying error) is kept.
    private func labelTimeoutLocked(_ result: Result<Data, Error>) -> Result<Data, Error> {
        guard case .failure(let error) = result, let urlError = error as? URLError, urlError.code == .timedOut else { return result }
        var info = (urlError as NSError).userInfo
        guard info[ModelSilenceTimeout.silenceKey] == nil else { return result }
        info[ModelSilenceTimeout.silenceKey] = ProcessInfo.processInfo.systemUptime >= phaseDeadlineUptime - 0.001
        return .failure(URLError(.timedOut, userInfo: info))
    }

    // These are independent clocks even where provider defaults coincide. The
    // connect clock bounds request start through response headers; idle starts
    // at headers and resets on bytes (including SSE comments/heartbeats).
    // Only the immutable overall clock bounds a perpetually active stream.
    private func armPhaseTimerLocked(_ seconds: TimeInterval, phase: String) {
        phaseTimer?.cancel()
        phaseGeneration &+= 1
        let generation = phaseGeneration
        phaseDeadlineUptime = ProcessInfo.processInfo.systemUptime + seconds
        let timer = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.finish(.failure(URLError(.timedOut, userInfo: ["BrigliaResponsesDeadline": phase,
                                                                ModelSilenceTimeout.silenceKey: true])),
                        ifLocked: { self.phaseGeneration == generation })
        }
        phaseTimer = timer
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: timer)
    }

    func send(_ request: URLRequest, overallTimeout: TimeInterval = 360,
              connectTimeout: TimeInterval? = nil, idleTimeout: TimeInterval? = nil, subscription: Bool = false,
              siwc: Bool = false) async throws -> Data {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            try ModelRetry.checkSendForTesting()
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if completed { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                // SIWC: the same tolerant terminal assembly as the subscription
                // backend, its own error codes, SSE from the request contract.
                self.assembler.subscription = subscription || siwc
                self.assembler.siwc = siwc
                self.requestBody = request.httpBody
                self.continuation = continuation
                let task: URLSessionDataTask
                if let shared = SharedDataTaskSession.active {
                    // Linux: never one session per request (see SharedDataTaskSession).
                    // Every production caller sets request.timeoutInterval, which
                    // FoundationNetworking already preferred over the config value.
                    task = shared.dataTask(with: request, delegate: self)
                } else {
                    let config = URLSessionConfiguration.ephemeral
                    // Own the idle clock so its behavior matches FoundationNetworking
                    // and Darwin. URLSession's resource clock remains a second bound.
                    config.timeoutIntervalForRequest = overallTimeout
                    config.timeoutIntervalForResource = overallTimeout
                    let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                    self.session = session
                    task = session.dataTask(with: request)
                }
                self.task = task
                self.idleTimeout = idleTimeout ?? request.timeoutInterval
                armPhaseTimerLocked(connectTimeout ?? request.timeoutInterval, phase: "connect")
                let timer = DispatchWorkItem { [weak self] in
                    // Same clock, same moment as before; `finish` labels it
                    // (silent only if the connect/idle clock had expired too:
                    // equal clocks, e.g. 1200/1200 on custom endpoints, race).
                    self?.finish(.failure(URLError(.timedOut, userInfo: ["BrigliaResponsesDeadline": "overall"])))
                }
                overallTimer = timer
                DispatchQueue.global().asyncAfter(deadline: .now() + overallTimeout + Self.overallTimerDelay, execute: timer)
                task.resume(); lock.unlock()
            }
        }, onCancel: { self.finish(.failure(CancellationError())) })
    }

    private func finish(_ result: Result<Data, Error>, ifLocked predicate: () -> Bool = { true }) {
        lock.lock()
        guard !completed, predicate() else { lock.unlock(); return }
        completed = true
        let result = labelTimeoutLocked(result)
        let callback = continuation; continuation = nil
        let task = task; self.task = nil
        let session = session; self.session = nil
        overallTimer?.cancel(); overallTimer = nil
        phaseTimer?.cancel(); phaseTimer = nil
        phaseGeneration &+= 1
        lock.unlock()
        task?.cancel(); session?.invalidateAndCancel()
        callback?.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        guard !completed, let http = response as? HTTPURLResponse else {
            lock.unlock(); completionHandler(.cancel); return
        }
        self.response = http
        if http.statusCode == 200, let context = routingContext, context.subscriptionGeneration != nil,
           let value = http.value(forHTTPHeaderField: ResponsesTurn.header) {
            context.responsesTurn.receive(value, scope: context.responsesScope)
            receivedState = context.responsesTurn.value(for: context.responsesScope) != nil
        }
        armPhaseTimerLocked(idleTimeout, phase: "idle")
        // The pinned subscription endpoint always streams, but successful live
        // responses can omit Content-Type. Its request contract selects SSE;
        // HTTP failures still take the bounded JSON error path below.
        streamed = assembler.subscription || http.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true
        lock.unlock(); completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive bytes: Data) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        do {
            if !bytes.isEmpty { armPhaseTimerLocked(idleTimeout, phase: "idle") }
            if streamed && response?.statusCode == 200 { try assembler.append(bytes) }
            else {
                let cap = response?.statusCode == 200 ? ResponsesLimits.roundBytes : 64 * 1024
                guard data.count + bytes.count <= cap else { throw ResponsesFailure.overflow }
                data.append(bytes)
            }
            lock.unlock()
        } catch { lock.unlock(); finish(.failure(error)) }
    }

    /// An answer that had begun and broke off. macOS calls that a lost
    /// connection; Linux has no code for curl's "partial transfer" and reports
    /// an unknown error (`_EasyHandle.urlErrorCode`). Every error with a name
    /// of its own (certificate, decoding, timeout, stop) stays what it is.
    static func brokenOff(_ error: Error, status: Int?) -> Error {
        status == 200 && (error as? URLError)?.code == .unknown ? ResponsesFailure.disconnected : error
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        let result: Result<Data, Error>
        do {
            if let error {
                throw Self.brokenOff(error, status: response?.statusCode)
            }
            guard let response else { throw ResponsesFailure.disconnected }
            guard response.statusCode == 200 else {
                if assembler.siwc, let failure = SIWCErrors.classify(status: response.statusCode, body: data) {
                    // GPT_APPLY_PATCH_PLAN §5.6 (stage 3): SIWC refusing the
                    // freeform entry itself (unsupported_capability naming it)
                    // takes the JSON fallback; every other SIWC error is as today.
                    if let custom = GPTCustomToolRejection.classifySIWCCapability(status: response.statusCode, rawBody: data,
                                                                                   requestBody: requestBody, underlying: failure) {
                        throw custom
                    }
                    throw failure
                }
                if assembler.subscription, let failure = SubscriptionEndpoint.providerError(status: response.statusCode, body: data) {
                    throw failure
                }
                detail = (Data(data.prefix(4_096)), PatientRetry.rawRetryAfter(response.value(forHTTPHeaderField: "Retry-After")))
                let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                let failure = ResponsesFailure.http(response.statusCode, seconds.map { $0.isFinite ? min(30, max(0, $0)) : 1 })
                // A recognised invalid-image 400 (bounded body, image-carrying
                // request) keeps its description; every other status, and its
                // 401 refresh / retry / Retry-After handling, is unchanged.
                let classified = ProviderImageRejection.classify(status: response.statusCode, rawBody: data,
                                                                 requestBody: requestBody, underlying: failure)
                // GPT_APPLY_PATCH_PLAN §5.6 precedence: SIWC/subscription,
                // then image rejection, then a freeform tool refusal.
                if classified is ResponsesFailure,
                   let custom = GPTCustomToolRejection.classify(status: response.statusCode, rawBody: data,
                                                                requestBody: requestBody, underlying: classified) {
                    throw custom
                }
                throw classified
            }
            result = .success(streamed ? try assembler.finish() : data)
        } catch { result = .failure(error) }
        lock.unlock(); finish(result)
    }
}
