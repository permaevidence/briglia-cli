import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Direct group only. Exercise the transition from solo to a registered
/// main in the host lab, without launching a supervisor or a setup process.
@MainActor
enum HostContractLegacyProvider {
    private static let active = ProviderProfiles.activeProfileKey
    private static let runtime = KeychainHelper.llmProviderKey
    private static let router = KeychainHelper.openRouterApiKeyKey
    private static let model = "lab/legacy"
    private static let secret = "SYNTHETIC-legacy-router"

    private static func isolated(_ log: HostCheckLog) -> Bool {
        let process = ProcessInfo.processInfo
        let prefix = "/tmp/bhc-"
        guard adaCLIVersion.hasSuffix("-dev"), process.processName != "briglia",
              AssistantProfile.isDefault, HostContractRoutePicker.checkRoots(log),
              let home = process.environment["HOME"], home.count > prefix.count,
              !home.dropFirst(prefix.count).contains("/"),
              StoragePaths.configRoot.path == home + "/c/briglia",
              StoragePaths.dataRoot.path == home + "/d/briglia",
              AssistantRegistry.Paths.live.root.path == home + "/d/briglia-shared" else { return false }
        var info = stat()
        guard lstat(home, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
        for path in [home + "/c", home + "/d"] {
            guard lstat(path, &info) == 0 ? info.st_mode & S_IFMT == S_IFDIR : errno == ENOENT else { return false }
        }
        for path in HostContractLab.roots + [AssistantRegistry.Paths.live.root.path] {
            if lstat(path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR,
                      (try? FileManager.default.contentsOfDirectory(atPath: path)) == [] else { return false }
            } else if errno != ENOENT { return false }
        }
        return true
    }

    static func run(_ log: HostCheckLog) {
        let ready = isolated(log) && !HostContractSelftest.groups.contains("legacy-provider")
        log.check("LP01 fresh private main roots and direct group only", ready)
        guard ready else { return }
        do { try exercise(log) }
        catch { log.check("LP fixture and storage operations completed", false) }
        log.check("LP15 synthetic files removed", isolated(log))
    }

    private static func exercise(_ log: HostCheckLog) throws {
        let paths = AssistantRegistry.Paths.live
        let file = HostStoredState.settingsFile
        let roots = HostContractLab.roots + [paths.root.path]
        try StoragePaths.ensureRootsChecked()
        defer {
            _ = unlink(file.path)
            _ = unlink(StoragePaths.configRoot.appendingPathComponent("secrets.lock").path)
        }
        try KeychainHelper.saveBatch([runtime: "openrouter", router: secret, KeychainHelper.openRouterModelKey: model,
                                      KeychainHelper.textOnlyModelEnabledKey: "true", SetupWizard.completeKey: "true",
                                      ProviderAccounts.backendMigrated: "1"])
        log.check("LP02 solo starts with only the legacy choice",
                  !ProviderAccounts.enabled && KeychainHelper.load(key: active) == nil
                  && ProviderProfiles.activeProfile() == nil && HostDiscover.reply()["provider_configured"] as? String == "not_known")
        ProviderProfiles.ensureMigrated()
        let migrated = try ProviderAccounts.read(StoragePaths.configRoot)
        log.check("LP03 ordinary solo migration saves the selected profile and vision setting",
                  migrated[active] == "openrouter" && migrated[ProviderProfiles.openrouterTextOnlyKey] == "true")

        try PrivateStorage.ensureDirectory(paths.root, mode: 0o700)
        let main = AssistantRegistry.newRecord(name: AssistantProfile.defaultName, displayName: "Lab",
                                               generation: "00000000-0000-4000-8000-000000000001")
        try AssistantRegistry.write(.init(version: 1, records: [main]), paths)
        defer { _ = unlink(paths.registry.path) }
        let explicit = HostDiscover.reply()
        let display = explicit["display"] as? [String: Any]
        log.check("LP04 a registered main keeps its saved profile and model",
                  ProviderAccounts.enabled && KeychainHelper.load(key: active) == "openrouter"
                  && explicit["provider_configured"] as? Bool == true
                  && display?["provider"] as? String == ProviderProfiles.Profile.openrouter.displayName
                  && display?["model"] as? String == model)

        try KeychainHelper.saveBatch([active: String?.none, runtime: "openrouter", ProviderProfiles.openrouterTextOnlyKey: String?.none])
        let bytes = try Data(contentsOf: file)
        let legacy = try ProviderAccounts.decode(bytes)
        let before = HostContractLab.treeFingerprint(roots)
        let writes = KeychainHelper._testWriteCount
        log.check("LP05 deleting the selection leaves the runtime, account and setup intact",
                  legacy == migrated.filter { $0.key != active && $0.key != ProviderProfiles.openrouterTextOnlyKey }
                  && legacy[runtime] == "openrouter" && legacy[router] == secret && legacy[SetupWizard.completeKey] == "true")
        let reply = HostDiscover.reply()
        let unknown = reply["display"] as? [String: Any]
        log.check("LP06 discovery reports one unknown provider decision without disclosing the account",
                  reply["provider_configured"] as? String == "not_known" && unknown?["provider"] as? String == "not_known"
                  && unknown?["model"] as? String == "not_known" && reply["name_configured"] as? Bool == false
                  && PreparedChange.jsonText(reply)?.contains(secret) == false)
        let effective = try KeychainHelper.strictSnapshot()
        let picker = RoutePicker.snapshot(RoutePicker.projectedStore(effective), migratingFrom: effective)
        log.check("LP07 runtime, picker and captured settings retain the inferred selection",
                  effective[active] == "openrouter" && ProviderProfiles.activeProfile() == .openrouter
                  && PhoneRoute.current().provider == "openrouter" && picker.active == "openrouter"
                  && SettingsCapture.evaluate(store: effective) { KeychainHelper.load(key: active) == "openrouter" })
        log.check("LP08 raw reads still see absence after cached effective reads",
                  KeychainHelper.load(key: active) == nil && KeychainHelper.loadIgnoringCapture(key: active) == nil
                  && KeychainHelper.load(key: router) == secret && KeychainHelper.load(key: SetupWizard.completeKey) == "true")
        log.check("LP09 reads leave every byte, setup flag and lab file unchanged",
                  (try? Data(contentsOf: file)) == bytes && KeychainHelper._testWriteCount == writes
                  && HostContractLab.treeFingerprint(roots) == before)

        ProviderProfiles.migrateActiveProfile()
        let saved = try ProviderAccounts.read(StoragePaths.configRoot)
        log.check("LP10 explicit migration persists the selection and refreshes the cached read",
                  saved == migrated && KeychainHelper.load(key: active) == "openrouter"
                  && HostDiscover.reply()["provider_configured"] as? Bool == true)
        try KeychainHelper.saveBatch([active: String?.none, runtime: String?.none])
        let unselected = HostDiscover.reply()
        log.check("LP11 a saved account without a selected provider stays unconfigured",
                  unselected["provider_configured"] as? Bool == false && KeychainHelper.load(key: active) == nil
                  && (unselected["display"] as? [String: Any])?["provider"] is NSNull)
        try KeychainHelper.saveBatch([active: "openai", runtime: "openrouter"])
        let prior = try Data(contentsOf: file)
        ProviderProfiles.migrateActiveProfile()
        log.check("LP12 an explicit profile without its key takes precedence over a configured legacy runtime",
                  KeychainHelper.load(key: active) == "openai" && ProviderProfiles.activeProfile() == .openai
                  && HostDiscover.reply()["provider_configured"] as? Bool == false && (try? Data(contentsOf: file)) == prior)
        try KeychainHelper.save(key: active, value: "invalid-profile")
        log.check("LP13 a malformed selection cannot become a known provider through inference",
                  KeychainHelper.load(key: active) == "invalid-profile"
                  && HostDiscover.reply()["provider_configured"] as? String == "not_known")
        let broken = Data("{".utf8)
        try PrivateStorage.writeAtomically(broken, to: file, mode: 0o600)
        log.check("LP14 unreadable settings never reuse the cached profile or account",
                  HostDiscover.reply()["provider_configured"] as? String == "not_known"
                  && HostStoredState.settings().value == nil && KeychainHelper.load(key: active) == nil
                  && KeychainHelper.load(key: router) == nil && (try? Data(contentsOf: file)) == broken)
    }
}
