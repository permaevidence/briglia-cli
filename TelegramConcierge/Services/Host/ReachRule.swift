import BrigliaLink
import Foundation

/// When Briglia can still be reached after a removal: the Mac app starter's
/// rule (Mac app plan §7.1, 0.2.80 `keep_a_way`). Briglia can be reached
/// when Telegram is configured (a bot token and a chat id are stored), or
/// when at least one phone counts: the phone app switch saved on, a usable
/// saved relay address, and a pairing a restart would recover that the
/// phone link writer confirmed for the saved key (`PhoneLinkRecovery`).
enum ReachRule {
    static func phoneSwitchSaved(_ store: [String: String]) -> Bool {
        PhoneAppSwitch.parse(store[KeychainHelper.phoneAppEnabledKey]) ?? PhoneAppSwitch.defaultOn
    }

    /// After the Telegram bot is removed, from `store` (the store as the
    /// change would leave it): whether a way remains, and if not, why. A
    /// phone counts only with the saved switch on, a usable saved relay
    /// address, and, by C.0, a pairing a restart would recover from the
    /// saved files that the writer confirmed for the stored key (decoded
    /// exactly). Nothing is removed on a guess.
    enum BotWay: Equatable { case remains, none, notKnown, notRecoverable, notConfirmed }

    static func wayAfterBotRemoval(_ store: [String: String], directory: URL = StoragePaths.dataRoot) -> BotWay {
        guard phoneSwitchSaved(store) else { return .none }
        guard let hex = store[KeychainHelper.phoneLinkKeyKey], !hex.isEmpty else { return .none }
        // The relay address file: absent or decodable (an unreadable one
        // pauses the service), with an address the endpoint accepts.
        switch savedRelayUsable(PhoneLinkDisk(directory: directory).loadRelays(), accepts: { PhoneLinkService.Configuration().endpoint($0) != nil }) {
        case true?: break
        case false?: return .none
        case nil: return .notKnown
        }
        guard let secret = try? LinkSecretKey(hex: hex) else { return .notKnown }
        guard PhoneLinkRecovery.replaceable(directory: directory),
              PhoneLinkRecovery.recoverableDevices(assistant: secret.publicKey, directory: directory) != nil else { return .notRecoverable }
        guard case .value(let relays) = PhoneLinkDisk(directory: directory).loadRelays(),
              let countable = PhoneLinkRecovery.countable(keyHex: hex, relays: relays, directory: directory) else { return .notKnown }
        if countable.recovered.isEmpty { return .none }
        if !countable.confirmed.isEmpty { return .remains }
        // "Opening the app confirms it" only where a session still can.
        return countable.awaiting.isEmpty ? .notRecoverable : .notConfirmed
    }

    /// Whether the saved relay address file holds an address the service's
    /// endpoint conversion accepts (production: `wss://` only): true / false;
    /// nil when the file cannot be read. No file, `[]` or only invalid
    /// addresses: no relay set is made (`PhoneLinkService.plug`), and
    /// recovery does not substitute the default list. Addresses the service
    /// retains for phones told about a change are not counted.
    static func savedRelayUsable(_ stored: PhoneLinkStored<[String]>, accepts: (String) -> Bool) -> Bool? {
        switch stored {
        case .absent: return false
        case .unreadable: return nil
        case .value(let list): return list.contains(where: accepts)
        }
    }

    static let botLastWayMessage = "Removing the Telegram bot would leave no way to talk to Briglia: no paired phone with the phone app on. Nothing was removed."
    static let botWayNotKnownMessage = "Briglia could not confirm that a paired phone remains, so the Telegram bot was not removed."
    static let botChangedMessage = "The Telegram bot is not the one you asked to remove: it was changed or removed meanwhile. Nothing was removed."
    static let phoneLastWayMessage = "Removing this phone would leave no way to talk to Briglia: no Telegram bot and no other paired phone with the phone app on. Nothing was removed."
    static let phoneWayNotKnownMessage = "Briglia could not confirm that another way to talk to it remains (its settings or phone link files cannot be read right now), so the phone was not removed."
    static let phoneNotRecoverableMessage = "Briglia could not confirm that your other phone would still reach it after a restart (its phone link files do not all read as they should), so this phone was not removed."
    static let phoneNotConfirmedMessage = "Briglia could not yet confirm that your other phone can reach it with its current settings. Opening the Briglia app on that phone confirms it. This phone was not removed."
    static let botNotConfirmedMessage = "Briglia could not yet confirm that a paired phone can reach it with its current settings. Opening the Briglia app on the phone confirms it. The Telegram bot was not removed."
    static let botNotRecoverableMessage = "Briglia could not confirm that a paired phone would still reach it after a restart (its phone link files do not all read as they should), so the Telegram bot was not removed."
}

/// A bot removal's guards (setup-api `apply` `telegram.remove` with
/// `expect_masked_token` / `keep_a_way`, 0.2.80). At preparation both are
/// checked against the stored settings; at the settings writer's decision
/// point the mask is checked against the store as it is (before the generic
/// conflict check) and the remaining way against the store as the change
/// would leave it (before any durable effect).
struct TelegramRemoveGuard: Codable, Equatable {
    /// The removed bot's token as `status` masks it (`WizardIO.masked`): a
    /// confirmation of what was displayed (different tokens can share a
    /// mask; the full-value digests still catch a replacement).
    var expectMaskedToken: String?
    var keepAWay: Bool?

    /// `bot_changed` when the stored bot is not the one displayed.
    func maskRefusal(_ store: [String: String]) -> (code: String, message: String)? {
        guard let expected = expectMaskedToken else { return nil }
        // Masked exactly as `status` masks it (the stored value as is).
        let token = store[KeychainHelper.telegramBotTokenKey] ?? ""
        return token.isEmpty || WizardIO.masked(token) != expected ? ("bot_changed", ReachRule.botChangedMessage) : nil
    }

    /// `last_way` when no way would remain once the bot is gone from
    /// `projected` (the store as the change would leave it), or when that
    /// cannot be confirmed. A phone link key the change replaces with another
    /// one does not count: the pairing files on disk belong to the old key.
    func wayRefusal(projected: [String: String], current: [String: String]) -> (code: String, message: String)? {
        guard keepAWay == true else { return nil }
        let before = HostStoredState.nonEmpty(current, KeychainHelper.phoneLinkKeyKey)
        let after = HostStoredState.nonEmpty(projected, KeychainHelper.phoneLinkKeyKey)
        if let before, let after, before != after { return ("last_way", ReachRule.botWayNotKnownMessage) }
        switch ReachRule.wayAfterBotRemoval(projected) {
        case .remains: return nil
        case .none: return ("last_way", ReachRule.botLastWayMessage)
        case .notKnown: return ("last_way", ReachRule.botWayNotKnownMessage)
        case .notRecoverable: return ("last_way", ReachRule.botNotRecoverableMessage)
        case .notConfirmed: return ("last_way", ReachRule.botNotConfirmedMessage)
        }
    }
}
