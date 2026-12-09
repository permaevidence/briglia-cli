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

    /// A relay address as a list writes it, in the canonical form the relay
    /// set's health names relays in (`wss://host:443/`); text that is no
    /// relay address comes back as it is. One rule for doctor and
    /// `briglia phone relays list` (0.2.76, follow-up 23).
    static func canonicalText(_ text: String) -> String {
        (try? RelayEndpoint(address: text).text) ?? (try? RelayEndpoint(loopback: text).text) ?? text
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

/// The switch of the phone channel. Until 0.2.73 it was only the
/// environment variable `BRIGLIA_EXPERIMENTAL_PHONE=1` (plan §13); since the
/// phone-menu plan (PHONE_MENU_DEFAULT_ON_PLAN §3.1) it is a setting of the
/// profile, ON by default, that the environment can still force:
/// `=1` forces it on, `=0` forces it off, anything else leaves the setting.
///
/// The environment is read at every call, as before. The stored setting is
/// read once per process (`PhoneAppSwitch.processStored`): every gate of the
/// phone channel was built on a switch that does not change while the
/// process runs, so a saved change applies at the next start.
enum PhoneExperiment {
    static let key = "BRIGLIA_EXPERIMENTAL_PHONE"

    static func isEnabled(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        PhoneAppSwitch.effective(environment)
    }

    /// The explicit force-on of the environment: the lab overrides
    /// (`BRIGLIA_PHONE_LAB_RELAYS`, the hidden `__phone-sim` and
    /// `__phone-relay` tools) need it; a default never enables them.
    static func forcedOn(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment[key] == "1"
    }
}

/// The phone app's setting (secrets.json `ada.phoneApp.enabled`: "true" /
/// "false"; absent = the default, ON).
enum PhoneAppSwitch {
    static let defaultOn = true

    enum Source: String {
        case stored, `default`
        case environmentOn = "environment_on"
        case environmentOff = "environment_off"
    }

    /// What the environment forces, or nil.
    static func forced(_ environment: [String: String]) -> Bool? {
        switch environment[PhoneExperiment.key] {
        case "1": return true
        case "0": return false
        default: return nil
        }
    }

    /// A stored value as written ("true" / "false"); nil for anything else.
    static func parse(_ raw: String?) -> Bool? {
        switch raw {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }

    private enum Snapshot { case uninitialized, initialized(Bool?) }
    private static let snapshotLock = NSLock()
    nonisolated(unsafe) private static var snapshot: Snapshot = .uninitialized

    /// Selftests only: what the next initialization reads instead of the
    /// secret store (nil: the store).
    nonisolated(unsafe) static var storedReaderForTesting: (() -> String?)?

    /// The stored value of this process, read at its first use (the
    /// running assistant reads it while it is made, before any settings
    /// save). The read goes to the file, never to a settings capture's
    /// overlay.
    static var processStored: Bool? {
        snapshotLock.lock(); defer { snapshotLock.unlock() }
        if case .initialized(let value) = snapshot { return value }
        let raw = storedReaderForTesting.map { $0() } ?? KeychainHelper.loadIgnoringCapture(key: KeychainHelper.phoneAppEnabledKey)
        let value = parse(raw)
        snapshot = .initialized(value)
        return value
    }

    /// Reads the stored value now (idempotent).
    static func initialize() { _ = processStored }

    /// Selftests only: whether the stored value was read, and what it was.
    static var snapshotForTesting: (initialized: Bool, value: Bool?) {
        snapshotLock.lock(); defer { snapshotLock.unlock() }
        if case .initialized(let value) = snapshot { return (true, value) }
        return (false, nil)
    }

    /// Selftests only: forget the snapshot (the next use reads again).
    static func resetForTesting() {
        snapshotLock.lock(); snapshot = .uninitialized; snapshotLock.unlock()
    }

    /// The switch this process runs with.
    static func effective(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        forced(environment) ?? processStored ?? defaultOn
    }

    static func runningSource(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Source {
        switch forced(environment) {
        case true?: return .environmentOn
        case false?: return .environmentOff
        case nil: return processStored == nil ? .default : .stored
        }
    }

    /// The saved choice as it is now (a live read, for display only: it
    /// never gates anything in this process).
    static func saved() -> (on: Bool, source: Source) {
        let stored = parse(KeychainHelper.load(key: KeychainHelper.phoneAppEnabledKey))
        return (stored ?? defaultOn, stored == nil ? .default : .stored)
    }

    /// The running process's state, the saved choice, and what a restart
    /// with the same environment would run with (PHONE_MENU_DEFAULT_ON_PLAN
    /// §3.3, §3.5). No secret is in it.
    static func state(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: Any] {
        let running = effective(environment)
        let saved = saved()
        let applies = forced(environment) ?? saved.on
        return [
            "running": ["on": running, "source": runningSource(environment).rawValue] as [String: Any],
            "saved": ["on": saved.on, "source": saved.source.rawValue] as [String: Any],
            "applies_on_restart": applies,
            "pending": running != applies,
        ]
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
