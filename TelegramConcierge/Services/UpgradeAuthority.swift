import BrigliaLink
import Foundation

/// Only identities, never a bot token or a phone secret. The same tuple is
/// the destination for a future device-specific result.
enum UpgradeAuthority: Codable, Hashable {
    // Exclude the phone's durable pairings write and link reset during
    // the final authorization and decision under intents.lock.
    static let publication = NSRecursiveLock()
    enum Validity { case valid, revoked, unknown }
    case terminal, app
    case telegram(bot: Int64, chat: Int64)
    case phone(device: String, pairing: String, generation: Int64, link: String, wipe: Int64, switchEpoch: String? = nil)

    var receivesText: Bool { self != .terminal && self != .app }

    var origin: String {
        switch self {
        case .terminal: return "terminal"
        case .app: return "app"
        case .telegram: return "telegram"
        case .phone: return "phone"
        }
    }

    static func telegram(_ settings: [String: String]) -> Self? {
        guard let raw = settings[KeychainHelper.telegramBotTokenKey],
              let colon = raw.firstIndex(of: ":"), let bot = Int64(raw[..<colon]), bot > 0,
              let chat = settings[KeychainHelper.telegramChatIdKey].flatMap(Int64.init), chat > 0 else { return nil }
        return .telegram(bot: bot, chat: chat)
    }

    static func phone(_ device: LinkDevice, link: String, epoch: String, wipe: Int64,
                      switchEpoch: String? = PhoneGrantEpoch.read()) -> Self {
        let id = ConversationManager.pairingID(assistant: link, phone: device.key,
                                              generation: device.pairingGeneration, pairedAt: device.pairedAt, resetEpoch: epoch)
        return .phone(device: device.key.hex, pairing: id, generation: device.pairingGeneration, link: link, wipe: wipe, switchEpoch: switchEpoch)
    }

    /// An explicit Off changes the durable epoch. A recovered link or
    /// restarted image does not by itself end this grant.
    func validity() -> Validity {
        if !receivesText { return .valid }
        guard let settings = HostStoredState.settings().value else { return .unknown }
        switch self {
        case .terminal, .app: return .valid
        case .telegram: return self == Self.telegram(settings) ? .valid : .revoked
        case .phone(let device, _, _, let identity, let wipe, let recorded):
            let current = PhoneGrantEpoch.read()
            guard current != PhoneLinkEpoch.unreadableMarker, recorded != PhoneLinkEpoch.unreadableMarker else { return .unknown }
            guard current == recorded else { return .revoked }
            if let raw = settings[KeychainHelper.phoneAppEnabledKey] {
                guard let enabled = PhoneAppSwitch.parse(raw) else { return .unknown }
                if !enabled { return .revoked }
            }
            guard PhoneExperiment.isEnabled(), let raw = settings[KeychainHelper.phoneLinkKeyKey] else { return .revoked }
            guard let key = try? LinkSecretKey(hex: raw) else { return .unknown }
            guard key.publicKey.hex == identity else { return .revoked }
            let epoch = PhoneLinkEpoch.read()
            guard epoch != PhoneLinkEpoch.unreadableMarker else { return .unknown }
            let bytes: [UInt8]
            switch HostStoredState.ReadOnlyLinkFiles().load(.pairings) {
            case .absent: return .revoked
            case .unreadable: return .unknown
            case .bytes(let data): bytes = data
            }
            guard let stored = try? AssistantLink.storedPairings(bytes),
                  let through = try? AssistantLink.storedDelegations(bytes) else { return .unknown }
            guard stored.wipe == wipe, let entry = (stored.devices + through).first(where: { $0.key.hex == device }),
                  self == Self.phone(entry, link: identity, epoch: epoch, wipe: wipe, switchEpoch: current) else { return .revoked }
            guard let association = entry.association else { return .valid }
            return Self.listed(association, for: key.publicKey, by: PhoneExtraMembership.live(directory: StoragePaths.dataRoot))
        }
    }

    /// Another assistant knows a phone through the first one: it is paired as
    /// long as the first one's list has it. A list that is just being written
    /// or cannot be read is no "no".
    static func listed(_ association: LinkAssociation, for key: LinkPublicKey, by membership: PhoneExtraMembership?) -> Validity {
        guard let view = try? membership?.view(key: key, lockOwnStore: false) else { return .unknown }
        return withExtendedLifetime(view) { view.authority.allows(association) ? .valid : .revoked }
    }
}

extension ConversationManager {
    func upgradeAuthority() throws -> UpgradeAuthority {
        if let capture = Self.commandCapture, capture.isOpen {
            guard let context = capture.upgradePhone else {
                guard capture.validity == nil else { throw UpgradeRefusal.revoked }
                return .terminal
            }
            let epoch = PhoneLinkEpoch.read()
            guard context.validity.isValid, epoch != PhoneLinkEpoch.unreadableMarker,
                  let service = phoneLink, let identity = service.assistantPublicKeyHex,
                  let device = service.pairedPhones()?.first(where: { $0.key.hex == context.device.hex }),
                  device.pairingGeneration == context.pairingGeneration,
                  service.snapshot().wipeGeneration == context.wipeGeneration else { throw UpgradeRefusal.revoked }
            return .phone(device, link: identity, epoch: epoch, wipe: context.wipeGeneration)
        }
        guard let settings = HostStoredState.settings().value,
              let authority = UpgradeAuthority.telegram(settings),
              case .telegram(_, let chat) = authority, replyAddress?.kind == .telegram,
              replyAddress?.chatId == String(chat) else { throw UpgradeRefusal.revoked }
        return authority
    }
}

/// Separate from the switch setting and the link's own reset epoch. No
/// pairing, route, or other phone setting changes when the switch goes Off.
enum PhoneGrantEpoch {
    static var url: URL { StoragePaths.configRoot.appendingPathComponent("upgrade-phone-epoch") }
    static func read() -> String? {
        switch HostFiles.read(url) {
        case .absent: return nil
        case .notKnown: return PhoneLinkEpoch.unreadableMarker
        case .value(let data):
            let value = String(decoding: data, as: UTF8.self)
            return UpgradeGeneration.hex(value) ? value : PhoneLinkEpoch.unreadableMarker
        }
    }
    static func revoke() throws {
        _ = try PrivateStorage.writeAtomicallyPhased(Data(HostContext.newInstanceID().utf8), to: url, mode: 0o600)
    }
}

extension UpgradeAuthority {
    static func serialized<T>(_ grants: [UpgradeIntent.Grant], for step: UpgradeIntent.Kind, _ body: () throws -> T) throws -> T {
        publication.lock()
        defer { publication.unlock() }
        guard grants.contains(where: { $0.steps.contains(step) && $0.authority.origin == "phone" }) else { return try body() }
        // Initialize the process switch before entering the non-reentrant lock.
        PhoneAppSwitch.initialize()
        var entered = false
        do {
            return try KeychainHelper.withStoreLock { _ in
                entered = true
                return try body()
            }
        } catch {
            // Unreadable settings cannot authorize a publication. Preserve
            // any uncertainty from a write once the critical section began.
            if entered { throw error }
            if error is KeychainHelper.StoreDamagedError || error is ProviderAccounts.Busy { throw UpgradeRefusal.busy }
            // Failure to open or lock the file is a persistent fault.
            throw UpgradeRefusal.unreadable
        }
    }
}
