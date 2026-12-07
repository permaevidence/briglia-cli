import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// MARK: - Downloads (plan §4.6 "Downloads", §5.3 address hints)
//
// - Each artifact has a list of addresses; then any extra addresses the
//   signed advisory gives for that exact fingerprint (§5.3; never a new
//   version or fingerprint).
// - No resume: up to 3 attempts per address, each from zero, only for
//   transient failures.
// - Size first: a status other than 200, a `text/html` body or a declared
//   length other than the pinned size is `network_blocked` (a captive
//   portal or proxy), not tampering; bytes beyond the pinned size abort.
// - The whole file is hashed before anything is extracted; HTTPS only, and
//   redirects are followed by hand so a downgrade is refused.

struct PackAddressHint: Codable, Equatable, Sendable {
    var sha256: String
    var urls: [String]
}

enum PackAddressHints {
    static let maxPerArtifact = 8

    /// The extra addresses for one artifact: only hints naming exactly its
    /// compiled fingerprint, only https (loopback http in development
    /// builds), de-duplicated against the compiled list, at most 8.
    static func extra(for artifact: PackArtifact, hints: [PackAddressHint]) -> [String] {
        var out: [String] = []
        for h in hints where h.sha256.lowercased() == artifact.sha256.lowercased() {
            for u in h.urls where PackDownloader.allowed(u) && !artifact.urls.contains(u) && !out.contains(u) {
                out.append(u)
            }
        }
        return Array(out.prefix(maxPerArtifact))
    }

    /// Hints from the verified local-tools advisory payload (provisional
    /// field `packAddressHints: [{sha256, urls}]`; its signer side and the
    /// strict schema are M6). Read leniently: anything malformed yields none.
    static func fromVerifiedAdvisory(_ payload: Data?) -> [PackAddressHint] {
        guard let payload, let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let raw = obj["packAddressHints"] as? [[String: Any]] else { return [] }
        return raw.prefix(256).compactMap { h in
            guard let sha = h["sha256"] as? String, PackPin.validDigest(sha.lowercased()),
                  let urls = h["urls"] as? [String] else { return nil }
            return PackAddressHint(sha256: sha.lowercased(), urls: Array(urls.prefix(maxPerArtifact)))
        }
    }
}

struct PackDownloadFailure: Error, Equatable {
    var cause: PackFailureReport.Cause
    var transient: Bool
    var details: [String: String]

    /// Fresh-Mac gate F1: what the reader sees (`/status`, doctor,
    /// `__office-convert`, the install line) for a failed download: plain
    /// words in `details["reason"]` and an instruction, instead of the bare
    /// cause name. Error code, message and address stay in `details`.
    var reportDetails: [String: String] {
        var d = details
        switch cause {
        case .offline: d["reason"] = "no internet connection (the download server could not be reached)"
        case .timeout:
            d["reason"] = details["stalled"] == "1" || details["bytes_received"] == "0"
                ? "the download timed out: no data arrived (the connection or a firewall may be blocking it)"
                : "the download timed out"
        default: break
        }
        return d
    }

    var userAction: String? {
        switch cause {
        case .network_blocked: return "This network is blocking downloads; try another Wi-Fi."
        case .offline, .timeout: return "Check the internet connection."
        default: return nil
        }
    }
}

/// Fresh-Mac gate F1 (silent-drop networks: captive portal, firewall): an
/// address that has delivered no byte for `limit` since its first request
/// is not retried. Its attempt ends as `timeout` and the fetch moves to the
/// next address; with none left the install fails as `timeout` (an ordinary
/// cool-down). An address that delivers bytes is never cut by this watch:
/// slow but progressing downloads keep the per-request idle timeout only.
final class PackStallWatch: @unchecked Sendable {
    static var defaultLimit: TimeInterval {
        if let ms = PackSeams.env("BRIGLIA_PACK_TEST_STALL_MS"), let v = Double(ms) { return v / 1000 }
        return 60
    }

    let limit: TimeInterval
    private let lock = NSLock()
    private let started = Date()
    private var bytes: Int64 = 0

    init(limit: TimeInterval = PackStallWatch.defaultLimit) { self.limit = limit }

    func received(_ n: Int) { lock.lock(); bytes += Int64(n); lock.unlock() }

    /// No byte yet from this address.
    var deliveredNothing: Bool { lock.lock(); defer { lock.unlock() }; return bytes == 0 }

    /// No byte from this address within `limit` of its first request.
    var expired: Bool { deliveredNothing && Date().timeIntervalSince(started) >= limit }

    /// A failure after which this address gets no further attempt.
    func abandons(_ f: PackDownloadFailure) -> Bool { f.cause == .timeout && deliveredNothing }
}

/// How many bytes a download may have. Every pack and the LibreOffice app
/// are pinned to an exact size and hash; Google's moving Chrome download has
/// neither (plan §26.3), only an allowed range: a declared length outside
/// it is refused up front and bytes beyond its upper bound abort, both as
/// `network_blocked` (a portal or proxy page, not tampering).
enum PackDownloadSize: Equatable, Sendable {
    case exact(Int64)
    case range(ClosedRange<Int64>)

    var upper: Int64 {
        switch self { case .exact(let n): return n; case .range(let r): return r.upperBound }
    }
    func admits(_ n: Int64) -> Bool {
        switch self { case .exact(let e): return n == e; case .range(let r): return r.contains(n) }
    }
    var isExact: Bool { if case .exact = self { return true }; return false }
    var text: String {
        switch self { case .exact(let n): return "\(n)"; case .range(let r): return "\(r.lowerBound)...\(r.upperBound)" }
    }
}

/// One HTTP(S) fetch into a file, synchronous (the supervisor has no run
/// loop of its own). Cancellation is polled.
final class PackDownloader: NSObject, @unchecked Sendable {
    struct Progress { var bytes: Int64; var total: Int64 }

    let size: PackDownloadSize
    /// The exact size (every pack); for a range, its upper bound.
    var expected: Int64 { size.upper }
    let destination: URL
    let shouldCancel: () -> Bool
    let onProgress: (Progress) -> Void
    static let idleTimeout: TimeInterval = 60
    static let maxRedirects = 5

    private let lock = NSLock()
    private var handle: FileHandle?
    private var hasher = SHA256()
    private var received: Int64 = 0
    private var failure: PackDownloadFailure?
    private var redirect: String?
    private var status = 0
    /// The length the server declared for this hop (-1: none).
    private var declared: Int64 = -1
    private var done = DispatchSemaphore(value: 0)

    convenience init(expected: Int64, destination: URL, shouldCancel: @escaping () -> Bool, onProgress: @escaping (Progress) -> Void) {
        self.init(size: .exact(expected), destination: destination, shouldCancel: shouldCancel, onProgress: onProgress)
    }

    init(size: PackDownloadSize, destination: URL, shouldCancel: @escaping () -> Bool, onProgress: @escaping (Progress) -> Void) {
        self.size = size; self.destination = destination
        self.shouldCancel = shouldCancel; self.onProgress = onProgress
    }

    /// When set, every hop's host (the first address and each redirect)
    /// must pass it (Chrome: Google's host only, §26.3); nil = any host
    /// `allowed` admits (every pack and LibreOffice: their hash pins them).
    var hostAllowed: ((String) -> Bool)?

    /// The per-address no-data watch (F1); nil = only the idle timeout.
    var stall: PackStallWatch?

    /// Bytes written by the last hop (the received file's size).
    var receivedBytes: Int64 { lock.lock(); defer { lock.unlock() }; return received }

    /// https, or http to a loopback host in development builds (selftests).
    static func allowed(_ s: String) -> Bool {
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(), let host = u.host, !host.isEmpty else { return false }
        if scheme == "https" { return true }
        if scheme == "http", PackSeams.isDev, ["127.0.0.1", "::1", "localhost", "[::1]"].contains(host.lowercased()) { return true }
        return false
    }

    /// Fetches `url` (following up to 5 redirects by hand) and returns the
    /// SHA-256 of what was received: exactly the pinned size, or, for a
    /// range, everything the server declared (or sent) within the range.
    func fetch(_ url: String) -> Result<String, PackDownloadFailure> {
        var current = url
        for _ in 0...Self.maxRedirects {
            guard Self.allowed(current), let u = URL(string: current) else {
                return .failure(.init(cause: .network_blocked, transient: false, details: ["url": current, "network_error": "refused address (not https)"]))
            }
            if let hostAllowed, !hostAllowed((u.host ?? "").lowercased()) {
                return .failure(.init(cause: .network_blocked, transient: false,
                                      details: ["url": current, "network_error": "refused address (host not allowed for this download)"]))
            }
            switch once(u) {
            case .finished(let sha): return .success(sha)
            case .failed(let f): return .failure(f)
            case .redirect(let next):
                guard let n = URL(string: next, relativeTo: u)?.absoluteURL.absoluteString else {
                    return .failure(.init(cause: .http, transient: false, details: ["url": current, "network_error": "unreadable redirect"]))
                }
                current = n
            }
        }
        return .failure(.init(cause: .http, transient: false, details: ["url": url, "network_error": "too many redirects"]))
    }

    private enum Once { case finished(String), failed(PackDownloadFailure), redirect(String) }

    private func reset() throws {
        lock.lock(); defer { lock.unlock() }
        try? handle?.close()
        FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600])
        guard let h = FileHandle(forWritingAtPath: destination.path) else { throw PackStoreError("cannot write \(destination.lastPathComponent)") }
        handle = h
        hasher = SHA256(); received = 0; failure = nil; redirect = nil; status = 0; declared = -1
        done = DispatchSemaphore(value: 0)
    }

    private func once(_ url: URL) -> Once {
        do { try reset() } catch {
            return .failed(.init(cause: .no_permission, transient: false, details: ["url": url.absoluteString, "network_error": "\(error)"]))
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = Self.idleTimeout
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task: URLSessionDataTask
        var session: URLSession?
        if let shared = SharedDataTaskSession.active {
            task = shared.dataTask(with: request, delegate: self)
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = Self.idleTimeout
            config.urlCache = nil
            let q = OperationQueue()
            q.maxConcurrentOperationCount = 1
            let s = URLSession(configuration: config, delegate: self, delegateQueue: q)
            session = s
            task = s.dataTask(with: request)
        }
        task.resume()
        var cancelled = false
        var stalled = false
        while done.wait(timeout: .now() + 0.2) == .timedOut {
            if !cancelled && shouldCancel() { cancelled = true; task.cancel() }
            if !cancelled && !stalled, let stall, stall.expired { stalled = true; task.cancel() }
        }
        session?.invalidateAndCancel()
        lock.lock(); defer { lock.unlock() }
        try? handle?.close(); handle = nil
        if cancelled { return .failed(.init(cause: .cancelled, transient: false, details: ["url": url.absoluteString])) }
        if stalled, received == 0 {
            return .failed(.init(cause: .timeout, transient: true,
                                 details: ["url": url.absoluteString, "stalled": "1", "bytes_received": "0",
                                           "network_error": "no data arrived within \(Int(stall?.limit ?? 0)) s"]))
        }
        if let redirect { return .redirect(redirect) }
        if var failure {
            if failure.cause == .timeout { failure.details["bytes_received"] = "\(received)" }
            return .failed(failure)
        }
        // Complete only at exactly the pinned size, or, for a range, at the
        // declared length (a close-delimited body must at least reach the
        // lower bound; it can never exceed the upper one, see didReceive).
        let complete: Bool
        switch size {
        case .exact(let e): complete = received == e
        case .range(let r): complete = declared >= 0 ? received == declared : received >= r.lowerBound
        }
        guard complete else {
            return .failed(.init(cause: .http, transient: true,
                                 details: ["url": url.absoluteString, "bytes_expected": declared >= 0 ? "\(declared)" : size.text,
                                           "bytes_received": "\(received)", "network_error": "the connection ended early"]))
        }
        return .finished(hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private func fail(_ f: PackDownloadFailure) { if failure == nil { failure = f } }

    static func classify(_ error: Error, url: String) -> PackDownloadFailure {
        let ns = error as NSError
        var d = ["url": url, "network_error": ns.localizedDescription]
        d["error_code"] = "\(ns.code)"
        guard ns.domain == NSURLErrorDomain else { return .init(cause: .http, transient: true, details: d) }
        switch ns.code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
             NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorInternationalRoamingOff,
             NSURLErrorDataNotAllowed:
            return .init(cause: .offline, transient: true, details: d)
        case NSURLErrorTimedOut:
            return .init(cause: .timeout, transient: true, details: d)
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
             NSURLErrorAppTransportSecurityRequiresSecureConnection:
            // A proxy or portal intercepting TLS, not the publisher.
            return .init(cause: .network_blocked, transient: false, details: d)
        default:
            return .init(cause: .http, transient: true, details: d)
        }
    }
}

extension PackDownloader: URLSessionDataDelegate, RoutedDataTaskDelegate {
    var refusesRedirects: Bool { true }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)   // followed by hand, so every hop is checked
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock(); defer { lock.unlock() }
        let http = response as? HTTPURLResponse
        status = http?.statusCode ?? 0
        let url = dataTask.originalRequest?.url?.absoluteString ?? ""
        if [301, 302, 303, 307, 308].contains(status), let loc = http?.value(forHTTPHeaderField: "Location") {
            redirect = loc
            completionHandler(.cancel); return
        }
        var d = ["url": url, "http_status": "\(status)"]
        let type = (http?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if !type.isEmpty { d["content_type"] = type }
        guard status == 200 else {
            let gone = status == 404 || status == 410
            fail(.init(cause: gone ? .upstream_gone : .http, transient: status >= 500 || status == 408 || status == 429, details: d))
            completionHandler(.cancel); return
        }
        if type.hasPrefix("text/html") {
            fail(.init(cause: .network_blocked, transient: false, details: d))
            completionHandler(.cancel); return
        }
        let declaredLength = response.expectedContentLength
        if declaredLength >= 0 && !size.admits(declaredLength) {
            d["bytes_expected"] = size.text; d["bytes_received"] = "0"; d["declared_length"] = "\(declaredLength)"
            fail(.init(cause: .network_blocked, transient: false, details: d))
            completionHandler(.cancel); return
        }
        declared = declaredLength
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard failure == nil, let handle else { lock.unlock(); dataTask.cancel(); return }
        received += Int64(data.count)
        if received > size.upper || (declared >= 0 && received > declared) {
            fail(.init(cause: .network_blocked, transient: false,
                       details: ["url": dataTask.originalRequest?.url?.absoluteString ?? "", "bytes_expected": declared >= 0 ? "\(declared)" : size.text,
                                 "bytes_received": "\(received)",
                                 "network_error": size.isExact ? "more bytes than the pinned size" : "more bytes than the allowed size"]))
            lock.unlock(); dataTask.cancel(); return
        }
        do { try handle.write(contentsOf: data) } catch {
            fail(.init(cause: .disk_full, transient: false, details: ["network_error": "\(error)"]))
            lock.unlock(); dataTask.cancel(); return
        }
        hasher.update(data: data)
        let p = Progress(bytes: received, total: declared >= 0 ? declared : size.upper)
        lock.unlock()
        stall?.received(data.count)
        onProgress(p)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        if let error, failure == nil, redirect == nil {
            let ns = error as NSError
            if !(ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) {
                fail(Self.classify(error, url: task.originalRequest?.url?.absoluteString ?? ""))
            }
        }
        let sem = done
        lock.unlock()
        sem.signal()
    }
}

// MARK: - The address loop with its hash rules (§4.6, §7.3)

enum PackFetchOutcome {
    case verified(URL, usedURL: String)
    /// Two different downloads did not match the pinned fingerprint.
    case refused(actual: [String], urls: [String])
    case failed(PackDownloadFailure)
}

enum PackFetch {
    static var backoff: [TimeInterval] {
        if let ms = PackSeams.env("BRIGLIA_PACK_TEST_BACKOFF_MS"), let v = Double(ms) { return [v / 1000, v / 1000] }
        return [1, 3]
    }

    /// Tries every address in order (compiled, then hints), up to 3
    /// attempts each for transient failures. A first hash mismatch discards
    /// the file and allows one clean re-download (the next address when
    /// there is one); a second mismatch is a refusal. `strict` (after a
    /// `retry`): the first mismatch is already the refusal.
    static func run(_ artifact: PackArtifact, hints: [PackAddressHint], to file: URL, strict: Bool,
                    shouldCancel: @escaping () -> Bool, progress: @escaping (PackDownloader.Progress) -> Void) -> PackFetchOutcome {
        let addresses = artifact.urls.filter(PackDownloader.allowed) + PackAddressHints.extra(for: artifact, hints: hints)
        guard !addresses.isEmpty else {
            return .failed(.init(cause: .upstream_gone, transient: false, details: ["network_error": "no usable address"]))
        }
        var mismatches: [String] = []
        var mismatchURLs: [String] = []
        var last: PackDownloadFailure?
        var index = 0
        var attemptsHere = 0
        var watch = PackStallWatch()
        while index < addresses.count {
            if shouldCancel() { return .failed(.init(cause: .cancelled, transient: false, details: [:])) }
            let url = addresses[index]
            if attemptsHere == 0 { watch = PackStallWatch() }   // each address gets its own no-data budget
            let d = PackDownloader(expected: artifact.size, destination: file, shouldCancel: shouldCancel, onProgress: progress)
            d.stall = watch
            attemptsHere += 1
            switch d.fetch(url) {
            case .success(let sha):
                if sha == artifact.sha256.lowercased() { return .verified(file, usedURL: url) }
                try? FileManager.default.removeItem(at: file)
                mismatches.append(sha); mismatchURLs.append(url)
                if strict || mismatches.count >= 2 { return .refused(actual: mismatches, urls: mismatchURLs) }
                // One clean re-download: the next address if any, else this one.
                if index + 1 < addresses.count { index += 1; attemptsHere = 0 }
            case .failure(let f):
                if f.cause == .cancelled { return .failed(f) }
                last = f
                if f.transient && attemptsHere < 3 && !watch.abandons(f) {
                    Thread.sleep(forTimeInterval: backoff[min(attemptsHere - 1, backoff.count - 1)])
                    if shouldCancel() { return .failed(.init(cause: .cancelled, transient: false, details: [:])) }
                    if !watch.expired { continue }   // F1: no new request once this address's no-data budget is spent
                }
                index += 1; attemptsHere = 0
            }
        }
        try? FileManager.default.removeItem(at: file)
        if mismatches.count == 1, let last {
            var l = last
            l.details["sha256_expected"] = artifact.sha256
            l.details["sha256_actual"] = mismatches[0]
            return .failed(l)
        }
        if mismatches.count == 1 {
            // The re-download address was this same one and it was the last.
            return .failed(.init(cause: .hash_mismatch, transient: false,
                                 details: ["sha256_expected": artifact.sha256, "sha256_actual": mismatches[0], "url": mismatchURLs[0]]))
        }
        return .failed(last ?? .init(cause: .upstream_gone, transient: false, details: [:]))
    }
}
