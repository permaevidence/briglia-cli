import BrigliaLink
import Foundation

/// Only identities, never a bot token or a phone secret. The same tuple is
/// the destination for a future device-specific result.
enum UpgradeAuthority: Codable, Hashable {
    // Exclude the phone's durable pairings write and link reset during
    // the final authorization and decision under intents.lock.
    static let publication = NSRecursiveLock()
    enum Validity { case valid, revoked, unknown }
    case terminal
    case telegram(bot: Int64, chat: Int64)
    case phone(device: String, pairing: String, generation: Int64, link: String, wipe: Int64)

    var origin: String {
        switch self {
        case .terminal: return "terminal"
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

    static func phone(_ device: LinkDevice, link: String, epoch: String, wipe: Int64) -> Self {
        let id = ConversationManager.pairingID(assistant: link, phone: device.key,
                                              generation: device.pairingGeneration, pairedAt: device.pairedAt, resetEpoch: epoch)
        return .phone(device: device.key.hex, pairing: id, generation: device.pairingGeneration, link: link, wipe: wipe)
    }

    /// C2 adds the durable switch-off revocation here. A recovered link or
    /// restarted image does not by itself end this grant.
    func validity() -> Validity {
        if self == .terminal { return .valid }
        guard let settings = HostStoredState.settings().value else { return .unknown }
        switch self {
        case .terminal: return .valid
        case .telegram: return self == Self.telegram(settings) ? .valid : .revoked
        case .phone(let device, _, _, let identity, let wipe):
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
            guard let stored = try? AssistantLink.storedPairings(bytes) else { return .unknown }
            guard stored.wipe == wipe, let entry = stored.devices.first(where: { $0.key.hex == device }) else { return .revoked }
            return self == Self.phone(entry, link: identity, epoch: epoch, wipe: wipe) ? .valid : .revoked
        }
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
