import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// The release verifier, shared: the pinned keys, the policy, envelope
// authentication and manifest validation, the anti-rollback trust store,
// bounded fetches and the install placement lock. Nothing here depends on
// the rest of the Briglia CLI, so the Mac app compiles this file byte for
// byte, pinned to a release tag's commit. What differs between hosts is
// passed in: the release repository (`ReleasePolicy.production`), the
// sequence floor a host embeds, where the trust file lives and how its
// folder and file are written (`ReleaseTrustStore`), and a host's own
// routing of data tasks (`BoundedHTTPRouting`).

/// One pinned Ed25519 release-verification key.
struct ReleaseKey {
    let keyId: String
    let publicKey: Data // exactly 32 raw bytes

    init?(keyId: String, publicKeyHex: String) {
        let hex = publicKeyHex.lowercased()
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(32)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.keyId = keyId
        self.publicKey = Data(bytes)
    }
}

/// The pinned production release-key set. Clients trust a SET so key
/// rotation can overlap (ship v1+v2, then sign with v2, then retire v1).
enum ReleaseKeys {
    // STAMP-KEYS-BEGIN — edited only by the key ceremony (production key)
    static let pinnedKeyHex: [(keyId: String, publicKeyHex: String)] = [
        (keyId: "briglia-cli-release-v1-94d967bae0867c2e",
         publicKeyHex: "621031636aa2bb2edb64a58f2f72de7bc3559b08d717c79b4251f8b1e35b8a95"),
    ]
    // STAMP-KEYS-END

    static let active: [ReleaseKey] = pinnedKeyHex.compactMap {
        ReleaseKey(keyId: $0.keyId, publicKeyHex: $0.publicKeyHex)
    }
}

/// What the verifier accepts: keys, channel, and where artifacts are allowed
/// to live. A host builds the production policy with
/// `production(repository:)`; tests build their own (test keys, a test
/// channel or artifact prefix).
struct ReleasePolicy {
    let keys: [ReleaseKey]
    let channel: String
    /// Allowed artifact URL prefix with "{version}" substituted at check
    /// time. Everything a manifest points at must live under this prefix.
    let artifactURLPrefix: String
#if TEST_RELEASE_POLICY
    /// Test policies only, never compiled into a shipped build: also accept
    /// a development build's version, "X.Y.Z-dev".
    var acceptsDevVersions = false
#endif

    /// The anti-rollback trust domain this policy's sequences belong to:
    /// channel + the pinned artifact location (which embeds the release
    /// repository). Sequences are compared only within one domain — see
    /// ReleaseTrustStore.
    var trustDomain: String { "\(channel)|\(artifactURLPrefix)" }

    /// The Briglia CLI's release channel.
    static let productionChannel = "briglia-cli"

    /// The production policy for releases published from `repository`
    /// ("owner/name"): the pinned key set, the CLI's channel, and that
    /// repository's version-pinned release downloads. The CLI passes the
    /// repository stamped into its build; the canonical one is
    /// "permaevidence/briglia-cli".
    static func production(repository: String) -> ReleasePolicy {
        ReleasePolicy(keys: ReleaseKeys.active, channel: productionChannel,
                      artifactURLPrefix: "https://github.com/\(repository)/releases/download/v{version}/")
    }
}

enum ReleaseVerifyError: Error, LocalizedError {
    case noPinnedKeys
    case envelopeTooLarge(Int)
    case malformedEnvelope(String)
    case unsupportedFormat(String)
    case wrongChannel(String)
    case unknownKey(String)
    case badSignature
    case payloadTooLarge(Int)
    case malformedManifest(String)
    case expired(String)
    case notYetValid(String)
    case badPlatformEntry(String)

    var errorDescription: String? {
        switch self {
        case .noPinnedKeys:
            return "this build carries no pinned release key — signed update checks are unavailable (development build)"
        case .envelopeTooLarge(let n):
            return "release envelope exceeds the \(ReleaseSigning.maxEnvelopeBytes)-byte limit (\(n) bytes) — refusing"
        case .malformedEnvelope(let why):
            return "malformed release envelope: \(why)"
        case .unsupportedFormat(let f):
            return "unsupported envelope format '\(f)'"
        case .wrongChannel(let c):
            return "envelope is for channel '\(c)', not this product's channel"
        case .unknownKey(let id):
            return "envelope signed by unknown key '\(id)' — not in this build's pinned key set"
        case .badSignature:
            return "release envelope signature is INVALID — refusing this metadata"
        case .payloadTooLarge(let n):
            return "release manifest exceeds the \(ReleaseSigning.maxPayloadBytes)-byte limit (\(n) bytes) — refusing"
        case .malformedManifest(let why):
            return "malformed release manifest: \(why)"
        case .expired(let when):
            return "release metadata expired \(when) — the release channel looks stale or frozen; not updating"
        case .notYetValid(let when):
            return "release metadata is published in the future (\(when)) — check this machine's clock; not updating"
        case .badPlatformEntry(let why):
            return "release manifest platform entry rejected: \(why)"
        }
    }
}

/// Verifies the signed release envelope (`manifest.sig.json`): strict
/// structure, strict canonical base64, a domain-separated Ed25519 signature
/// over `"ada-release-envelope-v1\\0" + channel + "\\0" + keyId + "\\0" + payload`
/// (`authenticateEnvelope`), then strict validation of the authenticated
/// schema-1 manifest payload (`validateManifest`). Every failure is a
/// distinct, actionable error; there is no fallback path.
enum ReleaseSigning {
    static let formatName = "ada-release-envelope-v1"
    static let maxEnvelopeBytes = 128 * 1024
    static let maxPayloadBytes = 64 * 1024
    /// Not-before tolerance for `published` (client clock skew allowance).
    static let clockSkewAllowance: TimeInterval = 24 * 3600
    /// Sanity ceiling for a single platform tarball.
    static let maxArtifactBytes: Int64 = 2 * 1024 * 1024 * 1024

    private struct Envelope: Decodable {
        let format: String
        let channel: String
        let keyId: String
        let payload: String
        let signature: String
    }

    struct Manifest {
        struct Platform {
            let url: String
            let sha256: String
            let size: Int64
        }
        let schema: Int
        let channel: String
        let sequence: Int
        let version: String
        let published: Date
        let expires: Date
        let platforms: [String: Platform]
        /// The authenticated payload bytes, for metadata parsed separately
        /// from (and after) this verification (a host's own fields, such as
        /// the CLI's security block and its update notice's content
        /// identity).
        var payload = Data()
        /// Not signed: the server's clock when it answered.
        var servedAt: Date?
    }

    private struct RawManifest: Decodable {
        struct RawPlatform: Decodable {
            let url: String
            let sha256: String
            let size: Int64
        }
        let schema: Int
        let channel: String
        let sequence: Int
        let version: String
        let published: String
        let expires: String
        let platforms: [String: RawPlatform]
    }

    /// Strict, canonical base64: decodes AND re-encodes to the identical
    /// string, so noncanonical trailing bits, whitespace, and length games
    /// are all rejected.
    static func strictBase64(_ string: String, field: String) throws -> Data {
        guard let data = Data(base64Encoded: string) else {
            throw ReleaseVerifyError.malformedEnvelope("field '\(field)' is not valid base64")
        }
        guard data.base64EncodedString() == string else {
            throw ReleaseVerifyError.malformedEnvelope("field '\(field)' is not canonical base64")
        }
        return data
    }

    static func domainInput(channel: String, keyId: String, payload: Data) -> Data {
        var input = Data("\(formatName)\0\(channel)\0\(keyId)\0".utf8)
        input.append(payload)
        return input
    }

    /// Raw Ed25519 verification (also used directly by the RFC 8032 vector
    /// selftests).
    static func ed25519Verify(publicKey: Data, signature: Data, message: Data) -> Bool {
        guard publicKey.count == 32, signature.count == 64,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
        else { return false }
        return key.isValidSignature(signature, for: message)
    }

    /// Authenticates the envelope and returns the authenticated payload
    /// bytes: strict structure, the policy's channel, a pinned key, strict
    /// canonical base64, the size limits and the domain-separated Ed25519
    /// signature. Nothing inside the payload is validated here; callers
    /// validate it next (`validateManifest`), and only then trust it.
    static func authenticateEnvelope(_ raw: Data, policy: ReleasePolicy) throws -> Data {
        guard !policy.keys.isEmpty else { throw ReleaseVerifyError.noPinnedKeys }
        guard raw.count <= maxEnvelopeBytes else {
            throw ReleaseVerifyError.envelopeTooLarge(raw.count)
        }
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: raw)
        } catch {
            throw ReleaseVerifyError.malformedEnvelope("not a valid envelope JSON object")
        }
        guard envelope.format == formatName else {
            throw ReleaseVerifyError.unsupportedFormat(envelope.format)
        }
        guard envelope.channel == policy.channel else {
            throw ReleaseVerifyError.wrongChannel(envelope.channel)
        }
        guard let key = policy.keys.first(where: { $0.keyId == envelope.keyId }) else {
            throw ReleaseVerifyError.unknownKey(envelope.keyId)
        }
        let signature = try strictBase64(envelope.signature, field: "signature")
        guard signature.count == 64 else {
            throw ReleaseVerifyError.malformedEnvelope("signature is \(signature.count) bytes, not 64")
        }
        let payload = try strictBase64(envelope.payload, field: "payload")
        guard payload.count <= maxPayloadBytes else {
            throw ReleaseVerifyError.payloadTooLarge(payload.count)
        }
        let message = domainInput(channel: envelope.channel, keyId: envelope.keyId, payload: payload)
        guard ed25519Verify(publicKey: key.publicKey, signature: signature, message: message) else {
            throw ReleaseVerifyError.badSignature
        }
        return payload
    }

    /// Full envelope verification: returns the authenticated, validated
    /// manifest or throws a distinct error. `now` is injectable for tests.
    static func verifyEnvelope(
        _ raw: Data, policy: ReleasePolicy, now: Date = Date()
    ) throws -> Manifest {
        try validateManifest(try authenticateEnvelope(raw, policy: policy), policy: policy, now: now)
    }

    private static func parseISO8601(_ string: String, field: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = formatter.date(from: string) else {
            throw ReleaseVerifyError.malformedManifest("'\(field)' is not an ISO 8601 timestamp")
        }
        return date
    }

    static let versionPattern = "^[0-9]+\\.[0-9]+\\.[0-9]+$"
#if TEST_RELEASE_POLICY
    /// Test policies only, never compiled into a shipped build: a
    /// development build's version.
    static let devVersionPattern = "^[0-9]+\\.[0-9]+\\.[0-9]+-dev$"
#endif

    /// Validates the AUTHENTICATED payload only — callers must have verified
    /// the signature first (verifyEnvelope does both).
    static func validateManifest(
        _ payload: Data, policy: ReleasePolicy, now: Date = Date()
    ) throws -> Manifest {
        let raw: RawManifest
        do {
            raw = try JSONDecoder().decode(RawManifest.self, from: payload)
        } catch {
            throw ReleaseVerifyError.malformedManifest("payload is not a valid manifest JSON object")
        }
        guard raw.schema == 1 else {
            throw ReleaseVerifyError.malformedManifest("unsupported schema \(raw.schema)")
        }
        guard raw.channel == policy.channel else {
            throw ReleaseVerifyError.wrongChannel(raw.channel)
        }
        guard raw.sequence >= 1 else {
            throw ReleaseVerifyError.malformedManifest("sequence \(raw.sequence) is not positive")
        }
        var versionAccepted = raw.version.range(of: versionPattern, options: .regularExpression) != nil
#if TEST_RELEASE_POLICY
        if !versionAccepted, policy.acceptsDevVersions {
            versionAccepted = raw.version.range(of: devVersionPattern, options: .regularExpression) != nil
        }
#endif
        guard versionAccepted else {
            throw ReleaseVerifyError.malformedManifest("version '\(raw.version)' is not exact SemVer")
        }
        let published = try parseISO8601(raw.published, field: "published")
        let expires = try parseISO8601(raw.expires, field: "expires")
        guard expires > now else {
            throw ReleaseVerifyError.expired(raw.expires)
        }
        guard published <= now.addingTimeInterval(clockSkewAllowance) else {
            throw ReleaseVerifyError.notYetValid(raw.published)
        }
        guard !raw.platforms.isEmpty else {
            throw ReleaseVerifyError.malformedManifest("manifest lists no platforms")
        }
        let allowedPrefix = policy.artifactURLPrefix
            .replacingOccurrences(of: "{version}", with: raw.version)
        var platforms: [String: Manifest.Platform] = [:]
        for (name, entry) in raw.platforms {
            guard entry.url.hasPrefix(allowedPrefix) else {
                throw ReleaseVerifyError.badPlatformEntry(
                    "\(name): url is outside the pinned release location")
            }
            let filename = String(entry.url.dropFirst(allowedPrefix.count))
            guard !filename.isEmpty,
                  filename.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil,
                  !filename.contains("..")
            else {
                throw ReleaseVerifyError.badPlatformEntry("\(name): url filename is not a plain asset name")
            }
            guard entry.sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
                throw ReleaseVerifyError.badPlatformEntry("\(name): sha256 is not 64 lowercase hex characters")
            }
            guard entry.size > 0, entry.size <= maxArtifactBytes else {
                throw ReleaseVerifyError.badPlatformEntry("\(name): size \(entry.size) is out of range")
            }
            platforms[name] = Manifest.Platform(url: entry.url, sha256: entry.sha256, size: entry.size)
        }
        return Manifest(
            schema: raw.schema, channel: raw.channel, sequence: raw.sequence,
            version: raw.version, published: published, expires: expires,
            platforms: platforms, payload: payload)
    }
}

/// Durable anti-rollback state: the highest release sequence this install
/// has ever successfully verified, PER TRUST DOMAIN (channel + pinned
/// artifact location, i.e. at least channel + repository). Sequences are
/// only comparable inside one signed channel served from one location — a
/// staging build's sequence 60 says nothing about production, so it must
/// never become production's floor. Written only AFTER a manifest passed
/// every check.
///
/// Every access runs under a cross-process flock(2) on a sibling lock file,
/// and a store is a locked read-modify-write that keeps `max(stored, new)`:
/// two concurrent update checks can never regress the floor (60 → 59),
/// whatever order their writes land in.
///
/// A read has three outcomes. A value. Absent or corrupt (an unrecognized
/// file, including the pre-domain v1 format whose single global sequence
/// cannot be attributed to a domain): reported, and treated as absent — the
/// host's embedded floor still applies, so a power-loss-corrupted file
/// bounds exposure instead of bricking updates. Unreadable (the file exists
/// but cannot be read): NOT KNOWN; no new release metadata is accepted
/// against it, and a store refuses rather than replace it.
struct ReleaseTrustStore {
    static let schemaVersion = 2

    struct State: Codable {
        var schema: Int
        var domains: [String: Int]
    }

    /// What a read found for one trust domain.
    enum Floor: Equatable {
        /// The highest sequence recorded for the domain.
        case value(Int)
        /// No file, or no entry for this domain: nothing recorded yet.
        case absent
        /// A file that is not a well-formed current-schema state: reported,
        /// and treated as absent.
        case corrupt
        /// A file that exists but cannot be read (permissions, I/O, not a
        /// regular file): not known.
        case unreadable(String)

        /// The recorded floor; nil when absent, corrupt or unreadable.
        var sequence: Int? {
            if case .value(let n) = self { return n }
            return nil
        }
        /// Why an existing file could not be read; nil otherwise.
        var unreadableReason: String? {
            if case .unreadable(let why) = self { return why }
            return nil
        }
    }

    /// The whole state file, read three ways.
    enum FileRead {
        case state(State)
        case absent
        case corrupt
        case unreadable(String)
    }

    /// The state file; its lock is the sibling `<file>.lock` (never the
    /// state file itself, which every store replaces by rename).
    let fileURL: URL
    /// Creates the folder that holds the file (the host's own folder rule).
    let prepareDirectory: (URL) throws -> Void
    /// Replaces the file with `data` atomically (a whole-file rename).
    let writeAtomically: (Data, URL) throws -> Void

    var lockURL: URL { fileURL.appendingPathExtension("lock") }

    struct LockError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// A store refused because the existing file cannot be read.
    struct UnreadableError: LocalizedError {
        let path: String
        /// Why the file could not be read.
        let reason: String
        var errorDescription: String? { "cannot read \(path) (\(reason)); it was left as it is" }
    }

    /// Runs `body` holding the cross-process lock (shared for readers,
    /// exclusive for writers). flock is advisory and dies with the process,
    /// so a crashed writer can never wedge later checks.
    private func withLock<T>(exclusive: Bool, _ body: () throws -> T) throws -> T {
        try prepareDirectory(fileURL.deletingLastPathComponent())
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw LockError(message: "cannot open \(lockURL.path): \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        guard flock(fd, exclusive ? LOCK_EX : LOCK_SH) == 0 else {
            throw LockError(message: "cannot lock \(lockURL.path): \(String(cString: strerror(errno)))")
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    /// nil when the bytes are not a well-formed current-schema state.
    static func parse(_ data: Data) -> State? {
        guard let state = try? JSONDecoder().decode(State.self, from: data),
              state.schema == schemaVersion,
              state.domains.values.allSatisfy({ $0 >= 1 })
        else { return nil }
        return state
    }

    /// The file at `url` read three ways, without the lock: absent only
    /// when nothing is there (ENOENT); anything that exists but cannot be
    /// read as a regular file is unreadable. Never blocks on a special file.
    static func readFile(at url: URL) -> FileRead {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            let code = errno
            return code == ENOENT ? .absent : .unreadable(String(cString: strerror(code)))
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .unreadable(String(cString: strerror(errno))) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return .unreadable("not a regular file") }
        let read = readAll(fd)
        guard let data = read.data else { return .unreadable(read.failure ?? "read failed") }
        guard let state = parse(data) else { return .corrupt }
        return .state(state)
    }

    /// The whole file, or why reading it failed.
    private static func readAll(_ fd: Int32) -> (data: Data?, failure: String?) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buffer.withUnsafeMutableBytes { raw in systemRead(fd, raw.baseAddress, raw.count) }
            if n > 0 { data.append(contentsOf: buffer[0..<n]); continue }
            if n == 0 { return (data, nil) }
            if errno == EINTR { continue }
            return (nil, String(cString: strerror(errno)))
        }
    }

    /// read(2), named by its module: this file declares nothing at the top
    /// level that could meet a host's own helpers.
    private static func systemRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
        #if canImport(Glibc)
        return Glibc.read(fd, buffer, count)
        #else
        return Darwin.read(fd, buffer, count)
        #endif
    }

    /// What this store records for `domain`.
    func floor(for domain: String) -> Floor {
        // If the lock cannot be taken (read-only location), a lockless read
        // is still consistent: stores are whole-file renames.
        let file = (try? withLock(exclusive: false) { Self.readFile(at: fileURL) }) ?? Self.readFile(at: fileURL)
        return Self.floor(of: file, for: domain)
    }

    /// The same three-way read without the lock and without creating
    /// anything, for read-only callers (a status line, an update notice).
    /// Consistent because every store is a whole-file rename.
    static func floor(at url: URL, for domain: String) -> Floor {
        floor(of: readFile(at: url), for: domain)
    }

    private static func floor(of file: FileRead, for domain: String) -> Floor {
        switch file {
        case .state(let state): return state.domains[domain].map { .value($0) } ?? .absent
        case .absent: return .absent
        case .corrupt: return .corrupt
        case .unreadable(let why): return .unreadable(why)
        }
    }

    /// Locked monotonic merge: persists max(stored, sequence) for `domain`,
    /// leaving every other domain untouched, and returns the value that is
    /// now on disk. A corrupt existing file is replaced (it carried no
    /// trustworthy floor to preserve); an unreadable one is refused and left
    /// as it is (it may hold every domain's floor).
    @discardableResult
    func store(_ sequence: Int, domain: String) throws -> Int {
        try merging(sequence, domain: domain) { $0 }
    }

    /// Keep the floor locked until the caller has recorded its decision.
    func merging<T>(_ sequence: Int, domain: String, decide: (Int) throws -> T) throws -> T {
        precondition(sequence >= 1, "release sequences are positive")
        return try withLock(exclusive: true) {
            var state: State
            switch Self.readFile(at: fileURL) {
            case .state(let existing): state = existing
            case .absent, .corrupt: state = State(schema: Self.schemaVersion, domains: [:])
            case .unreadable(let why):
                throw UnreadableError(path: fileURL.path, reason: why)
            }
            let merged = max(state.domains[domain] ?? 0, sequence)
            state.domains[domain] = merged
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(state)
            try writeAtomically(data, fileURL)
            return try decide(merged)
        }
    }
}

/// A host's own routing of BoundedHTTP's data tasks. BoundedHTTP looks up a
/// conformance of BoundedHTTP itself at run time: the CLI declares one that
/// routes through its one process-wide session on Linux. Without one, every
/// fetch has its own ephemeral session.
protocol BoundedHTTPRouting {
    /// A task for `request` whose callbacks reach `delegate`, not yet
    /// resumed; nil for this fetch to use its own ephemeral session.
    static func routedDataTask(with request: URLRequest, delegate: BoundedHTTP.Delegate) -> URLSessionDataTask?
}

/// Size-bounded HTTP fetches for the update channel. Both paths enforce
/// their byte budget WHILE receiving (the task is cancelled the moment the
/// budget is exceeded), never after buffering an unbounded response.
final class BoundedHTTP: NSObject, @unchecked Sendable {
    struct FetchError: LocalizedError {
        enum Cause { case transport, size, destination }
        let message: String
        var cause: Cause = .transport
        var errorDescription: String? { message }
    }

    private let maxBytes: Int64
    private let destination: FileHandle?
    private var hasher = SHA256()
    private var received: Int64 = 0
    private var buffer = Data()
    private var httpStatus = 0
    private var servedAt: Date?
    private var overLimit = false
    private var writeError: Error?

    private init(maxBytes: Int64, destination: FileHandle?) {
        self.maxBytes = maxBytes
        self.destination = destination
    }

    /// Small metadata fetch fully into memory, hard byte cap.
    static func fetchData(url: URL, maxBytes: Int, timeout: TimeInterval = 60) async throws -> Data {
        try await fetchDated(url: url, maxBytes: maxBytes, timeout: timeout).0
    }

    /// The same, with the server's clock when it answered.
    static func fetchDated(url: URL, maxBytes: Int, timeout: TimeInterval = 60) async throws -> (Data, Date?) {
        let fetcher = BoundedHTTP(maxBytes: Int64(maxBytes), destination: nil)
        _ = try await fetcher.run(url: url, timeout: timeout)
        return (fetcher.buffer, fetcher.servedAt)
    }

    /// The answer's `Date`. GitHub's cache sets it anew for every answer and still says in `Age` how long it has kept it, so that
    /// isn't added: the server's clock would be ahead by it. From a cache that keeps the first `Date` it is too early, which waits longer.
    static func served(_ answer: HTTPURLResponse?) -> Date? {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "GMT")
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = answer?.value(forHTTPHeaderField: "Date").flatMap(format.date(from:)), date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }

    /// Streams an artifact to `file`, enforcing the authenticated exact size
    /// and computing SHA-256 incrementally. Returns the lowercase hex digest.
    static func downloadFile(
        url: URL, to file: URL, expectedBytes: Int64, timeout: TimeInterval = 600
    ) async throws -> String {
        FileManager.default.createFile(atPath: file.path, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: file.path) else {
            throw FetchError(message: "cannot open \(file.path) for writing", cause: .destination)
        }
        defer { try? handle.close() }
        let fetcher = BoundedHTTP(maxBytes: expectedBytes, destination: handle)
        _ = try await fetcher.run(url: url, timeout: timeout)
        guard fetcher.received == expectedBytes else {
            throw FetchError(message: "download is \(fetcher.received) bytes, expected \(expectedBytes) — refusing", cause: .size)
        }
        return fetcher.hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func run(url: URL, timeout: TimeInterval) async throws -> Int64 {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        let delegate = Delegate(owner: self)
        if let routing = (BoundedHTTP.self as Any.Type) as? BoundedHTTPRouting.Type,
           let task = routing.routedDataTask(with: request, delegate: delegate) {
            // The host's own session (the CLI's process-wide one on Linux):
            // never torn down here; the request carries the idle timeout.
            try await delegate.run(task)
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = timeout
            let delegateQueue = OperationQueue()
            delegateQueue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: delegateQueue)
            // invalidateAndCancel, not finishTasksAndInvalidate: by the time the
            // continuation resumed, the one task is settled — anything left is a
            // lingering keep-alive connection, and on Linux those can hold up
            // teardown of whatever the connection points at.
            defer { session.invalidateAndCancel() }
            try await delegate.run(session.dataTask(with: request))
        }
        if let writeError { throw writeError }
        guard httpStatus == 200 else {
            throw FetchError(message: "HTTP \(httpStatus) fetching \(url.absoluteString)")
        }
        return received
    }

    fileprivate func handleResponse(_ response: URLResponse) {
        let answer = response as? HTTPURLResponse
        httpStatus = answer?.statusCode ?? 0
        servedAt = Self.served(answer)
    }

    /// Returns false when the task must be cancelled (budget exceeded or the
    /// destination write failed).
    fileprivate func handleChunk(_ data: Data) -> Bool {
        received += Int64(data.count)
        if received > maxBytes {
            overLimit = true
            return false
        }
        if let destination {
            do {
                try destination.write(contentsOf: data)
            } catch {
                writeError = error
                return false
            }
            hasher.update(data: data)
        } else {
            buffer.append(data)
        }
        return true
    }

    fileprivate func finish(error: Error?, continuation: CheckedContinuation<Void, Error>) {
        if overLimit {
            continuation.resume(throwing: FetchError(
                message: "response exceeded the \(maxBytes)-byte limit — refusing", cause: .size))
        } else if let writeError {
            continuation.resume(throwing: writeError)
        } else if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    /// One fetch's callbacks (a host's routing hands them to its own
    /// session). Redirects are followed, the session default.
    final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let refusesRedirects = false
        let owner: BoundedHTTP
        var continuation: CheckedContinuation<Void, Error>?
        init(owner: BoundedHTTP) { self.owner = owner }

        // Cancel only this fetch, including on the shared Linux session.
        // Don't let cancellation race ahead of continuation registration.
        // The delegate still owns completion and the last destination write.
        private let startLock = NSLock()
        private var started = false
        private var cancelled = false

        func run(_ task: URLSessionDataTask) async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    self.continuation = continuation
                    task.resume()
                    startLock.lock()
                    started = true
                    let cancel = cancelled
                    startLock.unlock()
                    if cancel { task.cancel() }
                }
            } onCancel: {
                self.startLock.lock()
                self.cancelled = true
                let cancel = self.started
                self.startLock.unlock()
                if cancel { task.cancel() }
            }
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            owner.handleResponse(response)
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if !owner.handleChunk(data) {
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let continuation else { return }
            self.continuation = nil
            owner.finish(error: error, continuation: continuation)
        }
    }
}

/// The shared placement lock: `.briglia-install.lock` in the folder that
/// holds `briglia` and its bundle, with flock(2) semantics. Every Briglia
/// writer that knows it holds it around the renames that place the binary
/// and the bundle, and only around them: the CLI's upgrade, the Mac app's
/// install, and the installer script (through `lockf` or `flock`). Taken
/// after any upgrade lock, never before. The file stays; a free lock file is
/// harmless.
final class InstallPlacementLock {
    static let fileName = ".briglia-install.lock"

    struct Failure: LocalizedError {
        let message: String
        /// The folder's filesystem has no flock (ENOLCK, EOPNOTSUPP): no
        /// writer can lock there, so a host may place without the lock.
        var lockingUnsupported = false
        var errorDescription: String? { message }
    }

    private var fd: Int32

    private init(fd: Int32) { self.fd = fd }
    deinit { release() }

    /// Waits up to `timeout` seconds for the lock in `folder`; nil when
    /// another writer held it the whole time. Throws when the lock file
    /// cannot be opened or locked at all (never follows a link there).
    static func acquire(in folder: URL, timeout: TimeInterval) throws -> InstallPlacementLock? {
        let path = folder.appendingPathComponent(fileName).path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw Failure(message: "cannot open \(path): \(String(cString: strerror(errno)))")
        }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return InstallPlacementLock(fd: fd) }
            let code = errno
            guard code == EWOULDBLOCK || code == EINTR else {
                close(fd)
                throw Failure(message: "cannot lock \(path): \(String(cString: strerror(code)))",
                              lockingUnsupported: code == ENOLCK || code == EOPNOTSUPP || code == ENOTSUP)
            }
            if Date() >= deadline {
                close(fd)
                return nil
            }
            usleep(100_000)
        }
    }

    /// Releases the lock (also when the value goes away). Idempotent.
    func release() {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }
}
