import ArgumentParser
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

/// The monotonic release sequence this source tree publishes as. It doubles
/// as this binary's anti-rollback floor: signed release metadata with a lower
/// sequence is never accepted, whatever its version string says. The release
/// workflow's authorize job checks that this constant, the tag, and the
/// stamped version agree, and that the sequence is strictly greater than the
/// last successfully released one. Bump it in the release-prep commit.
let adaCLIReleaseSequence = 134

/// The canonical release repository this binary trusts artifacts from. The
/// staging pipeline stamps its own repo here (STAMP-RELEASE-REPO); production
/// builds always carry the canonical value.
let adaCLIReleaseRepository = "permaevidence/briglia-cli" // STAMP-RELEASE-REPO

/// The CLI's production policy: the shared verifier's, for the repository
/// stamped into this build. `effective` adds the development builds' test
/// channel overrides.
extension ReleasePolicy {
    static let production = ReleasePolicy.production(repository: adaCLIReleaseRepository)

    /// The policy live checks use. Identical to `.production` in every
    /// stamped release build. ONLY a "-dev" source build (never stamped by
    /// the release pipeline — the authorize job verifies stamping) honors
    /// the smoke-test overrides, so the end-to-end upgrade tests can serve
    /// a signed mock channel: BRIGLIA_RELEASE_TEST_KEY ("keyId:64hex", replaces
    /// the pinned key set) and BRIGLIA_RELEASE_URL_PREFIX (replaces the artifact
    /// prefix template). This is deliberately NOT a runtime escape hatch in
    /// released binaries: the gate is the compiled version constant.
    static var effective: ReleasePolicy {
        guard adaCLIVersion.hasSuffix("-dev") else { return .production }
        let env = ProcessInfo.processInfo.environment
        var keys = ReleaseKeys.active
        if let spec = env["BRIGLIA_RELEASE_TEST_KEY"] {
            let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2, let key = ReleaseKey(keyId: parts[0], publicKeyHex: parts[1]) {
                keys = [key]
            }
        }
        return ReleasePolicy(
            keys: keys,
            channel: "briglia-cli",
            artifactURLPrefix: env["BRIGLIA_RELEASE_URL_PREFIX"] ?? production.artifactURLPrefix)
    }
}

/// This installation's trust store (the shared `ReleaseTrustStore` with
/// the CLI's file location, private folders and durable writes).
extension ReleaseTrustStore {
    static var fileURL: URL {
        if let override = ProcessInfo.processInfo.environment["BRIGLIA_RELEASE_TRUST_FILE"] {
            return URL(fileURLWithPath: override)
        }
        // Machine-level (MULTI_ASSISTANT_PLAN §5.1): every assistant profile
        // uses default's trust floor, so an extra can never accept a release
        // older than one another assistant already verified.
        return MachinePaths.defaultDataRoot().appendingPathComponent("release_trust.json")
    }

    static var lockURL: URL { fileURL.appendingPathExtension("lock") }

    static var cli: ReleaseTrustStore {
        ReleaseTrustStore(fileURL: fileURL,
                          prepareDirectory: { try PrivateStorage.ensureDirectoryScoped($0) },
                          writeAtomically: { _ = try PrivateStorage.writeAtomically($0, to: $1) })
    }

    /// (sequence, corrupt, unreadable) for ONE trust domain: sequence nil
    /// when the file is absent, corrupt, unreadable, or has no entry for
    /// this domain; `unreadable` says why a file that exists could not be
    /// read (not known: no new release metadata is accepted against it).
    static func load(domain: String) -> (sequence: Int?, corrupt: Bool, unreadable: String?) {
        let floor = cli.floor(for: domain)
        return (floor.sequence, floor == .corrupt, floor.unreadableReason)
    }

    /// The locked monotonic merge (`store(_:domain:)` of the shared store).
    @discardableResult
    static func store(_ sequence: Int, domain: String) throws -> Int {
        try cli.store(sequence, domain: domain)
    }
}

/// On Linux, release downloads run on the process-wide session (see
/// SharedDataTaskSession); on macOS, one ephemeral session per fetch.
extension BoundedHTTP: BoundedHTTPRouting {
    static func routedDataTask(with request: URLRequest, delegate: BoundedHTTP.Delegate) -> URLSessionDataTask? {
        SharedDataTaskSession.active?.dataTask(with: request, delegate: delegate)
    }
}

extension BoundedHTTP.Delegate: RoutedDataTaskDelegate {}

/// Hidden verifier over a local envelope file, using the binary's own pinned
/// key set and policy — exactly what `check()` trusts. Used by the release
/// workflow's verify jobs (candidate + production) and by the Phase E
/// watcher; also handy for manual channel diagnostics.
struct VerifyEnvelopeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__verify-envelope",
        abstract: "Verify a signed release envelope with this binary's pinned keys.",
        shouldDisplay: false
    )

    @Argument(help: "Path to manifest.sig.json")
    var path: String

    @Option(help: "Fail unless the authenticated version equals this.")
    var expectVersion: String?

    @Option(help: "Fail unless the authenticated sequence equals this.")
    var expectSequence: Int?

    func run() throws {
        let raw = try Data(contentsOf: URL(fileURLWithPath: path))
        let manifest: ReleaseSigning.Manifest
        do {
            manifest = try ReleaseSigning.verifyEnvelope(raw, policy: .production)
        } catch {
            print("✖ VERIFY FAILED: \(error.localizedDescription)")
            throw ExitCode(1)
        }
        print("✔ envelope verified: \(manifest.channel) v\(manifest.version) sequence \(manifest.sequence)")
        for (platform, entry) in manifest.platforms.sorted(by: { $0.key < $1.key }) {
            print("  \(platform): \(entry.sha256)  \(entry.size) bytes")
            print("    \(entry.url)")
        }
        if let expectVersion, expectVersion != manifest.version {
            print("✖ expected version \(expectVersion), authenticated \(manifest.version)")
            throw ExitCode(1)
        }
        if let expectSequence, expectSequence != manifest.sequence {
            print("✖ expected sequence \(expectSequence), authenticated \(manifest.sequence)")
            throw ExitCode(1)
        }
    }
}

/// Hidden TEST-ONLY signer for the smoke suite's mock release channel:
/// derives a deterministic Ed25519 key from --seed-hex, signs the manifest
/// into a production-shaped envelope, and prints the keyId + public key so
/// the harness can hand them to the client via BRIGLIA_RELEASE_TEST_KEY.
/// Refuses to run in stamped release builds — same gate as the policy
/// overrides in ReleasePolicy.effective.
struct TestSignEnvelopeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__test-sign-envelope",
        abstract: "Sign a manifest with a throwaway test key (dev builds only).",
        shouldDisplay: false
    )

    @Argument(help: "Path to manifest.json")
    var manifestPath: String

    @Argument(help: "Output path for manifest.sig.json")
    var outputPath: String

    @Option(help: "64 hex chars deterministic key seed.")
    var seedHex: String

    func run() throws {
        guard adaCLIVersion.hasSuffix("-dev") else {
            print("✖ __test-sign-envelope is available only in -dev builds")
            throw ExitCode(1)
        }
        guard let seed = ReleaseSigningSelftest.hexData(seedHex), seed.count == 32 else {
            print("✖ --seed-hex must be 64 hex characters")
            throw ExitCode(1)
        }
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let publicKey = privateKey.publicKey.rawRepresentation
        let fingerprint = SHA256.hash(data: publicKey).map { String(format: "%02x", $0) }.joined()
        let keyId = "briglia-cli-release-v1-\(fingerprint.prefix(16))"
        let payload = try Data(contentsOf: URL(fileURLWithPath: manifestPath))
        let message = ReleaseSigning.domainInput(channel: "briglia-cli", keyId: keyId, payload: payload)
        let signature = try privateKey.signature(for: message)
        let envelope: [String: String] = [
            "format": ReleaseSigning.formatName,
            "channel": "briglia-cli",
            "keyId": keyId,
            "payload": payload.base64EncodedString(),
            "signature": signature.base64EncodedString(),
        ]
        let data = try JSONSerialization.data(withJSONObject: envelope)
        try data.write(to: URL(fileURLWithPath: outputPath))
        let publicKeyHex = publicKey.map { String(format: "%02x", $0) }.joined()
        print("keyId=\(keyId)")
        print("publicKeyHex=\(publicKeyHex)")
    }
}
