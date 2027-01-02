import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Which failures of a model request are worth another send. One list for the
/// Responses senders (main route, Sign in with ChatGPT and their two web
/// senders); the chat transport keeps its own, which already had all of them.
enum ModelRetry {
    /// The computer is offline or the provider's name could not be resolved.
    static func isOffline(_ error: Error) -> Bool {
        if let failure = error as? SubscriptionError { return failure.notSent }
        guard let code = (error as? URLError)?.code else { return false }
        return [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed].contains(code)
    }

    /// A failure of the connection, not an answer of the provider: offline, a
    /// timeout, a lost connection, or an answer that broke off before its end
    /// (`ResponsesFailure.disconnected`). Sending again is safe: tools run
    /// only after a complete, decoded answer, and nothing of an incomplete
    /// one is ever shown or run. The provider may have counted it, as with
    /// every other retry after a lost connection.
    static func isTransport(_ error: Error) -> Bool {
        if case ResponsesFailure.disconnected = error { return true }
        if isOffline(error) { return true }
        guard let code = (error as? URLError)?.code else { return false }
        return [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(code)
    }

    /// Development builds: raised in place of a model send (selftests).
    nonisolated(unsafe) static var failSendForTesting: (@Sendable () -> Error?)?
    static func checkSendForTesting() throws {
        guard adaCLIVersion.hasSuffix("-dev"), let error = failSendForTesting?() else { return }
        throw error
    }
}

/// The main conversational request waits for the network: while the computer
/// is offline or the provider's name does not resolve, it is sent again for
/// about two minutes (the waits add up to that; each try comes on top). One
/// allowance per request. Its own schedule, so an outage uses up none of the
/// ordinary retries. Every other request (summaries, subagents, the Web
/// researcher, the archive, probes) keeps the ordinary retries only.
///
/// Unlike the patient attempt after a rate limit this also covers the ChatGPT
/// routes: nothing reached the provider, so no plan limit is involved.
struct NetworkWait {
    static let delays: [TimeInterval] = [1, 2, 4, 8, 15, 30, 30, 30]

    /// As for the patient attempt: the spend-pause text, read after a wait.
    let admission: @Sendable () async -> String?
    private var used = 0

    /// nil when there is no main request, or for a server with a local name: a
    /// name that is missing there is a server that is switched off, and the
    /// user should hear that soon. (An address in numbers needs no lookup.)
    init?(_ main: PatientRetry?, endpoint: String) {
        guard let main, let host = URL(string: endpoint)?.host?.lowercased(),
              host.contains("."), !host.hasSuffix(".local") else { return nil }
        admission = main.admission
    }

    /// Waits when `error` is an outage: true = send again; false = not an
    /// outage, the ordinary rules decide. Throws when the time is used up,
    /// when paid work was paused meanwhile, or when the turn was stopped.
    mutating func waited(after error: Error, provider: String, model: String) async throws -> Bool {
        guard ModelRetry.isOffline(error) else { return false }
        guard used < Self.delays.count else {
            print("[NetworkWait] \(provider) still unreachable for \(model) after \(Int(Self.delays.reduce(0, +)))s; giving up")
            throw ProviderUnreachable(technical: error.localizedDescription)
        }
        let delay = Self.delays[used]
        used += 1
        print("[NetworkWait] \(provider) unreachable for \(model) (\(LogText.reason(error))); trying again in \(Int(delay))s (\(used)/\(Self.delays.count))")
        try await PatientRetry.sleep(delay)
        if let pause = await admission() { throw PatientRetrySpendPause(message: pause) }
        return true
    }
}

/// The main conversational request never got through: the description is the
/// technical one, the turn maps the type to a plain sentence.
struct ProviderUnreachable: LocalizedError {
    let technical: String
    var errorDescription: String? { technical }
}
