import BrigliaLink
import Foundation
import NIOSSL

/// Where one relay connection goes and how its peer is authenticated (phone
/// channel stage S4, plan §9.2).
///
/// **Production has one shape:** `wss://`, the address's own host and port,
/// full certificate and host-name verification against the system trust
/// store. `init(address:)` builds nothing else, and there is no value of
/// this type that turns verification off.
///
/// Two test seams exist, each tied to the loopback interface so that neither
/// can reach a relay on the network:
///
/// - `init(loopback:)`: `ws://` (no TLS) to `127.0.0.1` or `localhost` only.
///   This is how the fake relay server is reached by the selftests, by
///   `briglia __phone-sim` and by later stages' fixtures.
/// - `init(testing:dialPort:roots:)`: `wss://` with the address's host name
///   verified as in production, while the socket is opened to
///   `127.0.0.1:dialPort` whatever the address says. `roots` replaces the
///   system trust store by the given authorities, or keeps it when nil. Only
///   the transport selftest uses it (its TLS server lives on loopback).
struct RelayEndpoint: Sendable, Equatable {
    enum Refusal: Error, Equatable {
        /// Not a relay address of the link's profile (`RelayAddress`).
        case notAnAddress
        /// `ws://`: refused in production whatever the host.
        case plaintext
        /// `ws://` under the loopback seam, to a host that is not loopback.
        case notLoopback
        /// The loopback seam was given a `wss://` address.
        case notPlaintext
    }

    enum Trust: Sendable, Equatable {
        /// TLS, the system trust store.
        case system
        /// TLS, these authorities instead of the system's (PEM). Test seam.
        case roots([UInt8])
        /// No TLS: loopback only. Test seam.
        case none
    }

    let address: RelayAddress
    let trust: Trust
    /// Where the socket is opened.
    let dialHost: String
    let dialPort: Int

    /// The address as text, canonical: what a NIP-42 answer names.
    var text: String { address.canonical }
    var usesTLS: Bool { trust != .none }

    /// Production: `wss://` only.
    init(address text: String) throws {
        guard let address = RelayAddress(text) else { throw Refusal.notAnAddress }
        guard address.secure else { throw Refusal.plaintext }
        self.address = address
        trust = .system
        dialHost = address.host
        dialPort = address.port
    }

    /// The fake relay's seam: `ws://127.0.0.1:port` or `ws://localhost:port`.
    init(loopback text: String) throws {
        guard let address = RelayAddress(text) else { throw Refusal.notAnAddress }
        guard !address.secure else { throw Refusal.notPlaintext }
        guard RelayEndpoint.isLoopback(address.host) else { throw Refusal.notLoopback }
        self.address = address
        trust = .none
        // Never a name lookup: the seam cannot leave this machine even with
        // a hosts file that says otherwise.
        dialHost = "127.0.0.1"
        dialPort = address.port
    }

    /// The transport selftest's TLS seam: the name is verified as in
    /// production, the socket goes to loopback.
    init(testing text: String, dialPort: Int, roots: [UInt8]?) throws {
        guard let address = RelayAddress(text) else { throw Refusal.notAnAddress }
        guard address.secure else { throw Refusal.plaintext }
        self.address = address
        trust = roots.map { .roots($0) } ?? .system
        dialHost = "127.0.0.1"
        self.dialPort = dialPort
    }

    static func isLoopback(_ host: String) -> Bool {
        LinkText.same(host, "127.0.0.1") || LinkText.same(host, "localhost")
    }

    /// The name the certificate must be for, also sent as SNI. Nil for an
    /// IPv4 address: TLS has no SNI for one, and swift-nio-ssl then checks
    /// the certificate against the address the socket is connected to.
    var serverName: String? {
        let labels = address.host.utf8.split(separator: 0x2e, omittingEmptySubsequences: false)
        let numeric = labels.count == 4 && labels.allSatisfy { !$0.isEmpty && $0.allSatisfy { (0x30...0x39).contains($0) } }
        return numeric ? nil : address.host
    }

    /// The only TLS configuration the transport ever builds. Verification
    /// is always `.fullVerification` (chain and host name); the one thing a
    /// test seam can change is which authorities are trusted.
    func tlsConfiguration() throws -> TLSConfiguration? {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.minimumTLSVersion = .tlsv12
        configuration.certificateVerification = .fullVerification
        switch trust {
        case .none:
            return nil
        case .system:
            configuration.trustRoots = .default
        case .roots(let pem):
            configuration.trustRoots = .certificates(try NIOSSLCertificate.fromPEMBytes(pem))
        }
        return configuration
    }
}

/// The experimental switch of the phone channel (plan §13). Stage S4 uses
/// it for the two hidden tools that open sockets (`__phone-sim`,
/// `__phone-relay`); stage S5a puts the channel itself behind it.
enum PhoneExperiment {
    static let key = "BRIGLIA_EXPERIMENTAL_PHONE"

    static func isEnabled(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment[key] == "1"
    }
}

/// The clock the phone link's hosts read. Production reads the system
/// clock. The transport selftest moves it forward (never back) so that the
/// link's own schedules (5 s, 15 s, 60 s, 5 min) can be exercised over real
/// sockets without waiting for them.
final class PhoneLinkClock: @unchecked Sendable {
    private let lock = NSLock()
    private var offsetMilliseconds: Int64 = 0

    func now() -> LinkTime {
        lock.lock()
        defer { lock.unlock() }
        return LinkTime(milliseconds: Int64(Date().timeIntervalSince1970 * 1000) + offsetMilliseconds)
    }

    /// Test seam: the clock jumps forward.
    func advance(seconds: Int64) {
        lock.lock()
        offsetMilliseconds += max(0, seconds) * 1000
        lock.unlock()
    }
}
