import BrigliaLink
import Foundation

/// `briglia setup-api discover`: what a managing program needs to know about
/// this install before it starts or adopts anything, read from stored state.
///
/// Strictly read-only: no migration, no write (not even a folder or a
/// lease), no program run, no lock held longer than one probe. One JSON
/// object with every top-level key always present. An unreadable value
/// is "not_known", never zero, false or empty.
enum HostDiscover {
    static func reply() -> [String: Any] {
        let notKnown = HostStoredState.notKnown
        let settings = HostStoredState.settings()
        var out: [String: Any] = [
            "ok": true,
            "host_api": HostContext.apiVersion,
            "version": adaCLIVersion,
            "sequence": adaCLIReleaseSequence,
            "data_root": StoragePaths.dataRoot.path,
            "config_root": StoragePaths.configRoot.path,
            "capabilities": SetupAPICore.capabilities,
        ]
        let phones: HostStored<[String]>
        // One provider decision for the whole reply.
        var provider: HostStored<ProviderProfiles.Profile>?
        if let store = settings.value {
            let decided = HostStoredState.provider(store)
            provider = decided
            switch decided {
            case .value: out["provider_configured"] = true
            case .absent: out["provider_configured"] = false
            case .notKnown: out["provider_configured"] = notKnown
            }
            out["name_configured"] = HostStoredState.nonEmpty(store, KeychainHelper.userNameKey) != nil
            out["telegram_configured"] = HostStoredState.telegramConfigured(store)
            phones = HostStoredState.pairedPhoneNames(store)
            out["phone_switch_saved"] = PhoneAppSwitch.parse(store[KeychainHelper.phoneAppEnabledKey]) ?? PhoneAppSwitch.defaultOn
            out["keep_awake"] = KeepAwake.choice(fromStored: store[KeychainHelper.keepAwakeEnabledKey])
            out["telegram_pair_operation"] = HostStoredState.nonEmpty(store, KeychainHelper.telegramPairOperationKey).map { $0 as Any } ?? NSNull()
        } else {
            for key in ["provider_configured", "name_configured", "telegram_configured", "phone_switch_saved", "keep_awake",
                        "telegram_pair_operation"] { out[key] = notKnown }
            phones = .notKnown
        }
        out["phones_paired"] = phones.value.map { $0.count as Any } ?? notKnown
        let assistants = HostStoredState.assistants()
        #if os(macOS)
        out["assistants"] = withDisplayOffer(assistants, isDefault: AssistantProfile.isDefault,
                                             responderCDHash: ResponderIdentity.cdhash)
        #else
        out["assistants"] = assistants
        #endif
        out["display"] = HostStoredState.display(settings: settings, phones: phones, provider: provider)
        out["email"] = HostStoredState.email(settings)
        return out
    }

    /// Advertise only the read-only assistant-roster verb. A read can still fail.
    /// The Mac must independently match the responder, host_api 1 and exact
    /// data_root, then match the default generation on every roster for display only.
    static func withDisplayOffer(_ facts: [String: Any], isDefault: Bool,
                                 responderCDHash: String?) -> [String: Any] {
        // These are native runner facts. A cast alone can bridge NSNumber
        // between a boolean and an integer.
        func fact<T>(_ key: String, as _: T.Type) -> T? {
            guard let value = facts[key], type(of: value) == T.self else { return nil }
            return value as? T
        }

        guard isDefault, let responderCDHash, responderCDHash.utf8.count == 40,
              LinkHex.decode(responderCDHash) != nil,
              fact("runner_api", as: Int.self) == 1,
              fact("registry", as: Bool.self) == true,
              let generation = fact("main_generation", as: String.self),
              MachineDirectory.validGeneration(generation),
              fact("has_extras", as: Bool.self) != nil else { return facts }
        var result = facts
        result["display_roster_api"] = 1
        return result
    }
}
