import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// `setup-api discover`: every key, strictly read-only, "not_known" for what
/// cannot be read, and no secret in the output.
enum HostContractDiscover {
    static let token = "123456789:SYNTHETIC_bot_token_AAEzzzzzzzzzzzzzzzzzzzz"
    static let providerKey = "sk-or-SYNTHETIC-0000000000000000000000001111"
    static let mailKey = "am_SYNTHETIC_mail_key_000000000000wxyz"
    static let phoneKey = String(repeating: "ab", count: 32)

    static func discoverChild() -> (object: [String: Any]?, text: String, status: Int32) {
        let result = HostContractLab.run([HostContractLab.selfPath, "setup-api", "discover"], environment: HostContractLab.childEnvironment(), timeout: 60)
        return (HostContractLab.lastJSONLine(result.output), result.output, result.status)
    }

    static let keys = ["ok", "host_api", "version", "sequence", "data_root", "config_root", "provider_configured", "name_configured",
                       "telegram_configured", "phones_paired", "phone_switch_saved", "keep_awake", "telegram_pair_operation",
                       "assistants", "display", "email"]

    /// What the children this process has collected so far cost (page
    /// faults and context switches): it grows with every child that ran.
    static func childFaults() -> Int {
        #if os(macOS)
        var usage = rusage()
        getrusage(RUSAGE_CHILDREN, &usage)
        return Int(usage.ru_minflt) + Int(usage.ru_majflt) + Int(usage.ru_nvcsw) + Int(usage.ru_nivcsw)
        #else
        return 0
        #endif
    }

    static func liveChildren() -> Int {
        (LeftoverChildSweep.snapshot() ?? []).filter { $0.ppid == getpid() }.count
    }

    static func run(_ log: HostCheckLog) async {
        emptyInstall(log)
        StoragePaths.ensureRoots()
        seed()
        seededInstall(log)
        unreadable(log)
        mailProbe(log)
        HostContractRound6.registryNotKnown(log)
        extraOwnLogin(log)
    }

    /// An extra assistant whose own settings say it signed in to ChatGPT by
    /// itself (`own`): which sign-in files are read is decided from those
    /// settings, never from a second, lenient look at them (which, failing,
    /// points at the computer's files). Here the computer's store is empty
    /// and the assistant's own sign-in cannot be read: not known on both
    /// routes, never "not configured". Last in the group: it selects
    /// another assistant in this process while it runs.
    private static func extraOwnLogin(_ log: HostCheckLog) {
        guard getuid() != 0 else { return }
        func outcome(_ stored: HostStored<ProviderProfiles.Profile>) -> String {
            switch stored {
            case .value: return "configured"
            case .absent: return "absent"
            case .notKnown: return "not_known"
            }
        }
        // The roots this process resolved stand for the extra's own; the
        // computer's store is resolved afresh, from an empty folder.
        let own = StoragePaths.configRoot
        let machineHome = StoragePaths.dataRoot.deletingLastPathComponent().appendingPathComponent("machine-config")
        try? FileManager.default.createDirectory(at: machineHome, withIntermediateDirectories: true)
        let savedHome = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
        setenv("XDG_CONFIG_HOME", machineHome.path, 1)
        AssistantProfile.select("work")
        defer {
            AssistantProfile.select(AssistantProfile.defaultName)
            if let savedHome { setenv("XDG_CONFIG_HOME", savedHome, 1) } else { unsetenv("XDG_CONFIG_HOME") }
            KeychainHelper._testLenientReadEmpty = false
        }
        let apart = AssistantProfile.isExtra && MachinePaths.defaultConfigRoot().standardizedFileURL.path != own.standardizedFileURL.path
        try? PrivateStorage.ensureDirectory(own, mode: 0o700)
        var results: [String: String] = [:]
        for (route, file) in [("legacy", SubscriptionAuthStore(directory: own).file), ("siwc", SIWCStore(directory: own).registrationsFile)] {
            let existed = FileManager.default.fileExists(atPath: file.path)
            if !existed { try? PrivateStorage.writeAtomically(Data("{}".utf8), to: file, mode: 0o600) }
            chmod(file.path, 0o000)
            // (A second, lenient look at the settings would find nothing.)
            KeychainHelper._testLenientReadEmpty = true
            var store = [ProviderProfiles.activeProfileKey: "chatgpt", SubscriptionSharing.scopeKey: SubscriptionSharing.Scope.own.rawValue]
            if route == "siwc" { store[ChatGPTRoute.routeKey] = "siwc" }
            results[route + "-own"] = outcome(HostStoredState.provider(store))
            store.removeValue(forKey: SubscriptionSharing.scopeKey)
            results[route + "-shared"] = outcome(HostStoredState.provider(store))
            KeychainHelper._testLenientReadEmpty = false
            chmod(file.path, 0o600)
            if !existed { unlink(file.path) }
        }
        log.check("DN1f an extra assistant with its own ChatGPT sign-in that cannot be read is not known on both routes, also when a second look at its settings would find nothing (that look would point at the computer's empty store); without `own` the computer's store is read",
                  apart && results["legacy-own"] == "not_known" && results["siwc-own"] == "not_known"
                  && results["legacy-shared"] == "absent" && results["siwc-shared"] == "absent",
                  "apart=\(apart) \(results)")
    }

    /// `setup-api probe {"kind":"agentmail"}` says the KIND of failure as
    /// data: a key AgentMail refuses is not an AgentMail out of reach.
    private static func mailProbe(_ log: HostCheckLog) {
        func probe(_ base: String, key: String) -> [String: Any] {
            let result = HostContractLab.run([HostContractLab.selfPath, "setup-api", "probe"],
                                             environment: HostContractLab.childEnvironment(["BRIGLIA_DEV_PROBE_BASE": base]),
                                             input: "{\"kind\":\"agentmail\",\"api_key\":\"\(key)\"}", timeout: 60)
            return HostContractLab.lastJSONLine(result.output) ?? [:]
        }
        guard let server = LoopbackHTTP.start({ request in
            request.contains("Bearer am_good") ? (200, "{\"count\":1,\"inboxes\":[{\"inbox_id\":\"lab@agentmail.to\"}]}") : (401, "{\"message\":\"Unauthorized\"}")
        }) else { return log.check("MP0 the lab's loopback server starts", false) }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"
        let good = probe(base, key: "am_good_SYNTHETIC_key")
        log.check("MP1 an accepted key: ok, its inboxes, no reason code",
                  good["ok"] as? Bool == true && good["inboxes"] as? [String] == ["lab@agentmail.to"] && good["reason_code"] == nil, "\(good)")
        let refused = probe(base, key: "am_bad_SYNTHETIC_key")
        log.check("MP2 a key AgentMail refuses: ok false, reason_code refused",
                  refused["ok"] as? Bool == false && refused["reason_code"] as? String == "refused" && refused["reason"] is String, "\(refused)")
        server.stop()
        let gone = probe(base, key: "am_good_SYNTHETIC_key")
        log.check("MP3 AgentMail out of reach: ok false, reason_code unreachable",
                  gone["ok"] as? Bool == false && gone["reason_code"] as? String == "unreachable", "\(gone)")
    }

    private static func emptyInstall(_ log: HostCheckLog) {
        let fm = FileManager.default
        let first = discoverChild()
        log.check("DI1 on a computer with no install it answers one object with every key, exit 0",
                  first.status == 0 && first.object.map { o in keys.allSatisfy { o[$0] != nil } } == true, first.text)
        let o = first.object ?? [:]
        log.check("DI2 nothing is configured there: false, 0, the defaults, no receipt",
                  o["ok"] as? Bool == true && o["host_api"] as? Int == 1 && o["version"] as? String == adaCLIVersion
                  && o["sequence"] as? Int == adaCLIReleaseSequence && o["provider_configured"] as? Bool == false
                  && o["name_configured"] as? Bool == false && o["telegram_configured"] as? Bool == false && o["phones_paired"] as? Int == 0
                  && o["phone_switch_saved"] as? Bool == true && o["keep_awake"] as? Bool == true && o["telegram_pair_operation"] is NSNull
                  && o["data_root"] as? String == StoragePaths.dataRoot.path && o["config_root"] as? String == StoragePaths.configRoot.path, first.text)
        log.check("DI3 it created nothing: the roots still do not exist",
                  !fm.fileExists(atPath: StoragePaths.configRoot.path) && !fm.fileExists(atPath: StoragePaths.dataRoot.path)
                  && !fm.fileExists(atPath: AssistantRegistry.Paths.live.root.path))
    }

    private static func seed() {
        try? KeychainHelper.saveBatch([
            KeychainHelper.userNameKey: "Matteo", KeychainHelper.assistantNameKey: "Nora",
            ProviderProfiles.activeProfileKey: "openrouter", KeychainHelper.openRouterApiKeyKey: providerKey,
            KeychainHelper.openRouterModelKey: ProviderProfiles.openRouterSetupDefaultModel,
            KeychainHelper.telegramBotTokenKey: token, KeychainHelper.telegramChatIdKey: "4242",
            KeychainHelper.telegramBotUsernameKey: "nora_bot", KeychainHelper.phoneLinkKeyKey: phoneKey,
            KeychainHelper.emailCalendarProviderKey: "agentmail", KeychainHelper.agentMailApiKeyKey: mailKey,
            KeychainHelper.agentMailInboxAddressKey: "nora@agentmail.to",
            KeychainHelper.keepAwakeEnabledKey: "false", KeychainHelper.phoneAppEnabledKey: "false",
            KeychainHelper.telegramPairOperationKey: "op-7",
        ])
        try? PrivateStorage.writeAtomically(Data(pairings().utf8), to: StoragePaths.dataRoot.appendingPathComponent("phone-link.json"), mode: 0o600)
    }

    /// The phone link's pairings file with two phones, as the link writes
    /// it (real keys: the link's own loader must accept it).
    static func pairings(version: Int = 1, firstKey: String? = nil) -> String {
        let keys = ["01", "02"].map { (try? LinkSecretKey(hex: String(repeating: $0, count: 32)))?.publicKey.hex ?? "" }
        return "{\"v\":\(version),\"wipe\":0,\"pairings\":2,\"devices\":[{\"key\":\"\(firstKey ?? keys[0])\",\"name\":\"Matteo's iPhone\","
            + "\"paired\":1,\"pairing\":1,\"counter\":1,\"acked\":0,\"floor\":0,\"cutoff\":0,\"wipeAcked\":0},"
            + "{\"key\":\"\(keys[1])\",\"name\":\"iPad\",\"paired\":2,\"pairing\":2,\"counter\":1,\"acked\":0,\"floor\":0,"
            + "\"cutoff\":0,\"wipeAcked\":0}],\"retired\":[]}"
    }

    private static func seededInstall(_ log: HostCheckLog) {
        // A registry, and a supervisor for other assistants that runs (this
        // binary, started as the assistants page starts it).
        let paths = AssistantRegistry.Paths.live
        try? PrivateStorage.ensureDirectory(paths.root, mode: 0o700)
        let document = AssistantRegistry.Document(version: 1, records: [AssistantRegistry.newRecord(name: AssistantProfile.defaultName, displayName: "Nora")])
        try? PrivateStorage.writeAtomically((try? JSONEncoder().encode(document)) ?? Data(), to: paths.registry, mode: 0o600)
        let supervisor = HostContractLab.Child([HostContractLab.selfPath, "daemon", "--all", "--extras-only"],
                                               environment: HostContractLab.childEnvironment([AssistantProfile.experimentalKey: "1"]))
        _ = supervisor.start()
        defer { supervisor.kill9() }
        guard HostContractLab.waitUntil(30, { HostContractRoles.labSupervisor() != nil }) else {
            return log.check("DI4 the lab runs a supervisor", false, supervisor.text)
        }
        let roots = HostContractLab.roots + [paths.root.path]
        let before = HostContractLab.treeFingerprint(roots)
        let run = discoverChild()
        let after = HostContractLab.treeFingerprint(roots)
        let o = run.object ?? [:]
        log.check("DI4 a set-up install: provider, name, Telegram, two phones, both saved switches off, the receipt",
                  o["provider_configured"] as? Bool == true && o["name_configured"] as? Bool == true && o["telegram_configured"] as? Bool == true
                  && o["phones_paired"] as? Int == 2 && o["phone_switch_saved"] as? Bool == false && o["keep_awake"] as? Bool == false
                  && o["telegram_pair_operation"] as? String == "op-7", run.text)
        let assistants = o["assistants"] as? [String: Any] ?? [:]
        log.check("DI5 an assistants registry and a running supervisor are reported (the supervisor from the process table)",
                  assistants["registry"] as? Bool == true && assistants["supervisor"] as? Bool == true, "\(assistants)")
        let display = o["display"] as? [String: Any] ?? [:]
        log.check("DI6 the display block: the assistant's name, the provider and model in the menu's words, the bot's handle, the phones' names",
                  display["assistant_name"] as? String == "Nora" && display["provider"] as? String == ProviderProfiles.Profile.openrouter.displayName
                  && display["model"] as? String == HostStoredState.modelLabel(.openrouter, ProviderProfiles.openRouterSetupDefaultModel)
                  && display["telegram_bot"] as? String == "@nora_bot" && display["phones"] as? [String] == ["Matteo's iPhone", "iPad"], "\(display)")
        // The settings are read once. A second, lenient look that finds
        // nothing (the file not readable at that moment) changes no answer.
        KeychainHelper._testLenientReadEmpty = true
        let once = HostDiscover.reply()
        let lenientIsEmpty = KeychainHelper.load(key: KeychainHelper.openRouterApiKeyKey) == nil
        KeychainHelper._testLenientReadEmpty = false
        let onceDisplay = once["display"] as? [String: Any] ?? [:]
        log.check("DI6b the provider and its model come from the one snapshot that was read: a lenient second read that finds nothing does not turn a configured provider into absent, and the reply's two fields agree",
                  lenientIsEmpty && once["provider_configured"] as? Bool == true
                  && onceDisplay["provider"] as? String == ProviderProfiles.Profile.openrouter.displayName
                  && onceDisplay["model"] as? String == HostStoredState.modelLabel(.openrouter, ProviderProfiles.openRouterSetupDefaultModel),
                  "\(String(describing: once["provider_configured"])) \(onceDisplay)")
        let email = o["email"] as? [String: Any] ?? [:]
        log.check("DI7 the email block: the provider, the key's last four characters, the inbox",
                  email["provider"] as? String == "agentmail" && email["agentmail_key_last4"] as? String == "wxyz"
                  && email["agentmail_inbox"] as? String == "nora@agentmail.to", "\(email)")
        log.check("DI8 no key or token is in the output",
                  !run.text.contains(token) && !run.text.contains(providerKey) && !run.text.contains(mailKey) && !run.text.contains(phoneKey)
                  && !run.text.contains("SYNTHETIC"), run.text)
        log.check("DI9 it wrote nothing: every file under the roots and the shared folder has the bytes, size, mode and time it had (no lease, no lock, no migration)",
                  before == after && !before.isEmpty, "\(Set(after).symmetricDifference(Set(before)).sorted().prefix(6))")

        // In this process: no program is run.
        let faults = childFaults(), children = liveChildren()
        let inProcess = HostDiscover.reply()
        log.check("DI10 no program is run to answer (no child started, none collected)",
                  childFaults() == faults && liveChildren() == children && inProcess["phones_paired"] as? Int == 2)
        supervisor.kill9()
        _ = supervisor.wait(10)
        log.check("DI11 once that supervisor has ended, none is reported (its lock file stays, and is not looked at)",
                  (HostDiscover.reply()["assistants"] as? [String: Any])?["supervisor"] as? Bool == false
                  && FileManager.default.fileExists(atPath: paths.root.appendingPathComponent("supervisor.lock").path))

        // A store that names its provider only as older versions did.
        try? KeychainHelper.saveBatch([ProviderProfiles.activeProfileKey: String?.none, KeychainHelper.llmProviderKey: "openrouter"])
        log.check("DI12 a provider that only a migration could tell is not known (and nothing is migrated)",
                  HostDiscover.reply()["provider_configured"] as? String == "not_known"
                  && KeychainHelper.load(key: ProviderProfiles.activeProfileKey) == nil)
        // A short key shows none of itself.
        try? KeychainHelper.saveBatch([KeychainHelper.agentMailApiKeyKey: "short-key", KeychainHelper.emailCalendarProviderKey: "none",
                                       KeychainHelper.telegramBotUsernameKey: String?.none])
        let short = HostDiscover.reply()
        log.check("DI13 a key of ten characters or fewer shows none of itself; provider none; a bot whose handle is not stored is not known",
                  (short["email"] as? [String: Any])?["agentmail_key_last4"] as? String == "•••" && (short["email"] as? [String: Any])?["provider"] as? String == "none"
                  && (short["display"] as? [String: Any])?["telegram_bot"] as? String == "not_known")
    }

    private static func unreadable(_ log: HostCheckLog) {
        let nk = "not_known"
        // The pairings file, by the phone link's own rules.
        let pairingsFile = StoragePaths.dataRoot.appendingPathComponent("phone-link.json")
        func phones(_ contents: String) -> Any? {
            try? PrivateStorage.writeAtomically(Data(contents.utf8), to: pairingsFile, mode: 0o600)
            return HostDiscover.reply()["phones_paired"]
        }
        log.check("DN0 the lab's pairings file is one the phone link accepts (two phones)", phones(pairings()) as? Int == 2)
        _ = phones("{\"devices\":")
        let p = HostDiscover.reply()
        log.check("DN1 phones that cannot be read are not known, never zero",
                  p["phones_paired"] as? String == nk && (p["display"] as? [String: Any])?["phones"] as? String == nk && p["telegram_configured"] as? Bool == true)
        log.check("DN1b a pairings file of another version, or with a key the link rejects, is not known (a name alone is no paired phone)",
                  phones(pairings(version: 2)) as? String == nk && phones(pairings(firstKey: String(repeating: "zz", count: 32))) as? String == nk)
        _ = phones(pairings())
        try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: "not-a-key")
        let badKey = HostDiscover.reply()["phones_paired"]
        try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: phoneKey)
        log.check("DN1c a phone key the link would not accept is not known", badKey as? String == nk && HostDiscover.reply()["phones_paired"] as? Int == 2)

        // The ChatGPT login file.
        let auth = SubscriptionAuthStore().file
        if getuid() != 0 {
            let had = try? KeychainHelper.strictSnapshot()
            try? KeychainHelper.saveBatch([ProviderProfiles.activeProfileKey: "chatgpt", KeychainHelper.llmProviderKey: String?.none])
            let signedOut = HostDiscover.reply()["provider_configured"]
            try? PrivateStorage.ensureDirectory(auth.deletingLastPathComponent(), mode: 0o700)
            try? PrivateStorage.writeAtomically(Data("{}".utf8), to: auth, mode: 0o600)
            chmod(auth.path, 0o000)
            let unreadable = HostDiscover.reply()["provider_configured"]
            chmod(auth.path, 0o600)
            unlink(auth.path)
            try? KeychainHelper.saveBatch([ProviderProfiles.activeProfileKey: had?[ProviderProfiles.activeProfileKey],
                                           KeychainHelper.llmProviderKey: had?[KeychainHelper.llmProviderKey]])
            log.check("DN1d ChatGPT chosen with no login file is \"not configured\"; with a login file that cannot be read it is not known",
                      signedOut as? Bool == false && unreadable as? String == nk, "\(String(describing: signedOut)) \(String(describing: unreadable))")

            // The same on the route of the newer sign-in, whose records are
            // files of their own.
            let siwc = SIWCStore.resolved()
            try? KeychainHelper.saveBatch([ProviderProfiles.activeProfileKey: "chatgpt", KeychainHelper.llmProviderKey: String?.none,
                                           ChatGPTRoute.routeKey: "siwc"])
            let noRecords = HostDiscover.reply()["provider_configured"]
            try? PrivateStorage.ensureDirectory(siwc.registrationsFile.deletingLastPathComponent(), mode: 0o700)
            var results: [Any?] = []
            for file in [siwc.registrationsFile, siwc.tokenFile, siwc.keyFile] {
                let existed = FileManager.default.fileExists(atPath: file.path)
                if !existed { try? PrivateStorage.writeAtomically(Data("{}".utf8), to: file, mode: 0o600) }
                var info = stat()
                let mode = stat(file.path, &info) == 0 ? info.st_mode & 0o777 : 0o600
                chmod(file.path, 0o000)
                results.append(HostDiscover.reply()["provider_configured"])
                chmod(file.path, mode)
                if !existed { unlink(file.path) }
            }
            try? KeychainHelper.saveBatch([ProviderProfiles.activeProfileKey: had?[ProviderProfiles.activeProfileKey],
                                           KeychainHelper.llmProviderKey: had?[KeychainHelper.llmProviderKey],
                                           ChatGPTRoute.routeKey: had?[ChatGPTRoute.routeKey]])
            log.check("DN1e the same for Sign in with ChatGPT: no records is \"not configured\"; registrations, sign-in records or the integrity key that cannot be read are each not known",
                      noRecords as? Bool == false && results.count == 3 && results.allSatisfy { $0 as? String == nk },
                      "\(String(describing: noRecords)) \(results)")
        }

        // The shared folder (registry and supervisor lock).
        // (Not as root: nothing is unreadable to root.)
        let shared = AssistantRegistry.Paths.live.root.path
        if getuid() != 0 {
            chmod(shared, 0o000)
            let a = HostDiscover.reply()["assistants"] as? [String: Any] ?? [:]
            chmod(shared, 0o700)
            log.check("DN2 a shared folder that cannot be examined makes the registry not known, never false, and whether this installation's supervisor runs not known too (its lock file, the one a supervisor would hold, cannot be identified)",
                      a["registry"] as? String == nk && a["supervisor"] as? String == nk, "\(a)")
        }

        // The settings store.
        let store = StoragePaths.configRoot.appendingPathComponent("secrets.json")
        let saved = try? Data(contentsOf: store)
        try? PrivateStorage.writeAtomically(Data("{ not json".utf8), to: store, mode: 0o600)
        let run = discoverChild()
        let o = run.object ?? [:]
        let all = ["provider_configured", "name_configured", "telegram_configured", "phones_paired", "phone_switch_saved", "keep_awake",
                   "telegram_pair_operation"].allSatisfy { o[$0] as? String == nk }
        let display = o["display"] as? [String: Any] ?? [:]
        let email = o["email"] as? [String: Any] ?? [:]
        log.check("DN3 with settings that cannot be read, every value from them is not known (never false, zero or empty), and every key is still there",
                  run.status == 0 && all && keys.allSatisfy { o[$0] != nil } && o["ok"] as? Bool == true
                  && ["assistant_name", "provider", "model", "telegram_bot", "phones"].allSatisfy { display[$0] as? String == nk }
                  && ["provider", "agentmail_key_last4", "agentmail_inbox"].allSatisfy { email[$0] as? String == nk }, run.text)
        log.check("DN4 the damaged file is left exactly as it was", (try? Data(contentsOf: store)) == Data("{ not json".utf8))
        if let saved { try? PrivateStorage.writeAtomically(saved, to: store, mode: 0o600) }

        // The settings folder itself cannot be searched: nothing in it is
        // known to be absent.
        if getuid() != 0 {
            chmod(StoragePaths.configRoot.path, 0o000)
            let run = discoverChild()
            chmod(StoragePaths.configRoot.path, 0o700)
            let o = run.object ?? [:]
            log.check("DN5 a settings folder that cannot be searched: not known, never \"nothing is set up\"",
                      run.status == 0 && ["provider_configured", "name_configured", "telegram_configured", "phones_paired", "phone_switch_saved",
                                          "keep_awake", "telegram_pair_operation"].allSatisfy { o[$0] as? String == nk }, run.text)
        }
    }
}

/// A one-answer-per-connection HTTP server on loopback, for the lab.
final class LoopbackHTTP: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private var stopped = false
    private let lock = NSLock()

    private init(fd: Int32, port: UInt16) { self.fd = fd; self.port = port }

    static func start(_ answer: @escaping @Sendable (String) -> (Int, String)) -> LoopbackHTTP? {
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) } }
        guard bound == 0, listen(fd, 8) == 0 else { close(fd); return nil }
        let named = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        guard named == 0 else { close(fd); return nil }
        let server = LoopbackHTTP(fd: fd, port: UInt16(bigEndian: address.sin_port))
        Thread.detachNewThread {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { break }
                var buffer = [UInt8](repeating: 0, count: 16384)
                let n = read(client, &buffer, buffer.count)
                let (status, body) = answer(n > 0 ? String(decoding: buffer[0..<n], as: UTF8.self) : "")
                let text = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                _ = text.withCString { write(client, $0, strlen($0)) }
                close(client)
            }
        }
        return server
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
        shutdown(fd, Int32(SHUT_RDWR))
        close(fd)
    }
}

/// The keep-awake setting: `follow()` takes and releases with the saved
/// choice, by its own timer and at once on a save; the read-back.
enum HostContractKeepAwake {
    static func run(_ log: HostCheckLog) async {
        StoragePaths.ensureRoots()
        KeepAwake.followIntervalSeconds = 0.2
        var wanted = true
        KeepAwake.savedChoiceForTesting = { wanted }
        KeepAwake.follow()
        #if os(macOS)
        log.check("KA1 following with the choice on: the request is held and the system lists it for this process, type and name in one record",
                  KeepAwake.isHeld && KeepAwake.confirmation() == .yes)
        wanted = false
        log.check("KA2 the choice turned off: released within the timer, and the system no longer lists it",
                  HostContractLab.waitUntil(2) { !KeepAwake.isHeld } && KeepAwake.confirmation() == .no)
        wanted = true
        log.check("KA3 turned on again: taken again within the timer", HostContractLab.waitUntil(2) { KeepAwake.isHeld } && KeepAwake.confirmation() == .yes)
        KeepAwake.follow()
        let mine = (KeepAwake.ownAssertions() ?? []).filter { KeepAwake.listed([$0]) }
        log.check("KA4 following twice takes nothing twice", KeepAwake.isFollowing && mine.count == 1, "\(mine.count)")
        log.check("KA5 a record with the type but another name, or the name but another type, is not it",
                  !KeepAwake.listed([["AssertType": "PreventUserIdleSystemSleep", "AssertName": "Other"],
                                     ["AssertType": "PreventUserIdleDisplaySleep", "AssertName": KeepAwake.defaultReason]]))
        KeepAwake.ownAssertionsForTesting = { nil }
        let block = KeepAwake.statusBlock()
        log.check("KA6 a failed query is `unknown`, never \"not held\"",
                  KeepAwake.confirmation() == .unknown && block["confirmed"] as? String == "unknown" && block["held"] as? Bool == true && block["wanted"] as? Bool == true)
        KeepAwake.ownAssertionsForTesting = { [] }
        log.check("KA7 a query that worked and shows nothing is `no`, whatever this process believes", KeepAwake.confirmation() == .no && KeepAwake.isHeld)
        KeepAwake.ownAssertionsForTesting = nil
        wanted = false
        _ = HostContractLab.waitUntil(2) { !KeepAwake.isHeld }
        log.check("KA8 the status is the read-back, not the saved value: wanted off, not held, not listed",
                  KeepAwake.statusBlock()["wanted"] as? Bool == false && KeepAwake.statusBlock()["held"] as? Bool == false
                  && KeepAwake.statusBlock()["confirmed"] as? String == "no")
        wanted = true
        _ = HostContractLab.waitUntil(2) { KeepAwake.isHeld }
        KeepAwake.stopFollowing()
        log.check("KA9 stop following (the menu's hand-over): released, and the timer takes nothing back",
                  !KeepAwake.isHeld && !KeepAwake.isFollowing && !HostContractLab.waitUntil(0.6) { KeepAwake.isHeld })

        // A save by this process applies at once (the timer is far away).
        KeepAwake.savedChoiceForTesting = nil
        KeepAwake.followIntervalSeconds = 120
        KeepAwake.follow()
        let held = KeepAwake.isHeld
        try? KeychainHelper.save(key: KeychainHelper.keepAwakeEnabledKey, value: "false")
        let released = HostContractLab.waitUntil(1.5) { !KeepAwake.isHeld }
        try? KeychainHelper.delete(key: KeychainHelper.keepAwakeEnabledKey)
        let again = HostContractLab.waitUntil(1.5) { KeepAwake.isHeld }
        log.check("KA10 on when absent; a choice saved by this process applies at once, both ways", held && released && again)
        KeepAwake.stopFollowing()
        log.check("KA11 the status says what is wanted from the settings as they were read: on when absent, off when saved off, and not_known when they cannot be read (never the default)",
                  KeepAwake.statusBlock(settings: .value([:]))["wanted"] as? Bool == true
                  && KeepAwake.statusBlock(settings: .value([KeychainHelper.keepAwakeEnabledKey: "false"]))["wanted"] as? Bool == false
                  && KeepAwake.statusBlock(settings: .notKnown)["wanted"] as? String == HostStoredState.notKnown)
        holders(log)
        #else
        log.check("KA1 following holds nothing on this system and does not fail", !KeepAwake.isHeld && KeepAwake.isFollowing)
        KeepAwake.stopFollowing()
        #endif
        KeepAwake.followIntervalSeconds = 5
        await HostContractRound6.keepAwakeValues(log)
    }

    #if os(macOS)
    /// The offline menu left open and the quick setup waiting at a prompt,
    /// as real processes: each holds while the saved choice is on and lets
    /// go within its timer when it is turned off.
    private static func holders(_ log: HostCheckLog) {
        for (name, arguments, ready) in [("the offline menu left open", ["menu"], "/start?t="),
                                         ("the quick setup waiting at a prompt", ["quicksetup"], ":")] {
            try? KeychainHelper.delete(key: KeychainHelper.keepAwakeEnabledKey)
            let child = HostContractLab.Child([HostContractLab.selfPath] + arguments, environment: HostContractLab.childEnvironment())
            guard child.start() else { log.check("KH \(name) starts", false); continue }
            let up = HostContractLab.waitUntil(40) { child.text.contains(ready) }
            let holding = HostContractLab.waitUntil(10) { KeepAwake.assertions(ofPid: child.pid).map { KeepAwake.listed($0) } == true }
            log.check("KH1 \(name) holds the request while the saved choice is on", up && holding, child.text.suffix(400).description)
            try? KeychainHelper.save(key: KeychainHelper.keepAwakeEnabledKey, value: "false")
            let released = HostContractLab.waitUntil(9) { KeepAwake.assertions(ofPid: child.pid).map { !KeepAwake.listed($0) } == true }
            log.check("KH2 \(name) releases it within its timer when the choice is turned off", released && child.process.isRunning)
            kill(child.pid, SIGINT)
            if child.wait(15) == nil { log.check("KH3 \(name) ends on Ctrl-C", false) }
        }
        try? KeychainHelper.delete(key: KeychainHelper.keepAwakeEnabledKey)
    }
    #endif
}
