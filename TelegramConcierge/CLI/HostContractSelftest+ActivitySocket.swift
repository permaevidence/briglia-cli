#if os(macOS)
import CoreFoundation
import Darwin
import Foundation

/// Direct group only. The caller supplies a fresh private home and image,
/// with networking confined to loopback and the lab's Unix sockets.
enum HostContractActivitySocket {
    private typealias Object = [String: Any]
    private typealias Child = HostContractLab.Child
    private static let main = "ac71be30-79af-48df-86c1-013e9abf2401"
    private static let work = "ac71be30-79af-48df-86c1-013e9abf2402"
    private static let lab = "ac71be30-79af-48df-86c1-013e9abf2403"
    private static let nonce = "9ba7c682ae5f4193b2a1fc63548ead07"
    private static let model = "socket-fixture-model"
    private static let name = "Clover"

    // Check the invocation before resolving any storage or starting a listener.
    private static func isolated(_ env: [String: String], home: String) -> Bool {
        let process = ProcessInfo.processInfo
        let image = process.processName
        guard adaCLIVersion.hasSuffix("-dev"), AssistantProfile.isDefault, MemberEntry.current == nil,
              image.range(of: #"\Abriglia-mw-p[0-9a-f]{14}\z"#, options: .regularExpression) != nil,
              home.range(of: #"\A/Users/Shared/bp-[0-9A-F]{8}-[0-9A-F]{3}/home\z"#, options: .regularExpression) != nil,
              env["CFFIXED_USER_HOME"] == home, env["XDG_DATA_HOME"] == home + "/.local/share",
              env["XDG_CONFIG_HOME"] == home + "/.config", env["BRIGLIA_RELEASE_TRUST_FILE"] == home + "/trust.json",
              env["BRIGLIA_BLOB_GUARD"] == "1", env["BRIGLIA_TEST_NO_BROWSER_BOOTSTRAP"] == "1",
              env["BRIGLIA_DEV_QUICKSETUP_STUBS"] == "1", env["BRIGLIA_QUICKSETUP_NO_BROWSER"] == "1",
              env["BRIGLIA_ENVELOPE_URL"] == nil, env[Supervisor.supervisedKey] == nil,
              let argv = CommandLine.arguments.first, (argv as NSString).lastPathComponent == image,
              let bundle = Bundle.main.executableURL, bundle.lastPathComponent == image,
              let actual = ProcessIdentity.executable(getpid()), (actual as NSString).lastPathComponent == image,
              actual == HostContractLab.selfPath, bundle.path == actual,
              URL(fileURLWithPath: argv).standardizedFileURL.path == actual else { return false }
        return FileManager.default.homeDirectoryForCurrentUser.path == home && BlobHTTP.networkGuard
    }

    private static func absent(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == -1 && errno == ENOENT
    }

    private static func fresh(_ home: String) -> Bool {
        let config = home + "/.config", data = home + "/.local/share"
        guard StoragePaths.dataRoot.path == data + "/briglia", StoragePaths.configRoot.path == config + "/briglia",
              AppChatSocketServer.socketURL.path == data + "/briglia/app-chat.sock",
              AssistantRegistry.Paths.live.registry.path == data + "/briglia-shared/registry.json",
              KeychainHelper.secretStorePath == config + "/briglia/secrets.json",
              ReleaseTrustStore.fileURL.path == home + "/trust.json" else { return false }
        // Walk without following links. Never adopt or clear existing data.
        for path in [(home as NSString).deletingLastPathComponent, home, config, data] {
            guard (try? PhoneOperationStore.openRoot(URL(fileURLWithPath: path, isDirectory: true))) != nil
            else { return false }
        }
        for path in [StoragePaths.dataRoot.path, StoragePaths.configRoot.path, MachinePaths.sharedRoot().path,
                     data + "/briglia-profiles", config + "/briglia-profiles"] where !absent(path) {
            guard (try? PhonePrivateFile.directory(URL(fileURLWithPath: path, isDirectory: true))) != nil,
                  (try? FileManager.default.contentsOfDirectory(atPath: path))?.isEmpty == true else { return false }
        }
        return AssistantRegistry.presence() == .absent && absent(AppChatSocketServer.socketURL.path)
            && absent(KeychainHelper.secretStorePath) && absent(ReleaseTrustStore.fileURL.path)
    }

    private static func seed(_ base: String) throws -> MachineDirectory.Roster {
        try StoragePaths.ensureRootsChecked()
        try KeychainHelper.saveBatch([
            KeychainHelper.llmProviderKey: "openai_compatible",
            KeychainHelper.openAICompatibleBaseURLKey: base + "/v1",
            KeychainHelper.openAICompatibleModelKey: model,
            KeychainHelper.openAICompatibleApiKeyKey: "socket-SYNTHETIC",
            KeychainHelper.assistantNameKey: name,
            KeychainHelper.telegramBotTokenKey: HostContractPairing.token,
            KeychainHelper.telegramChatIdKey: "4242",
            KeychainHelper.phoneAppEnabledKey: "false",
            KeychainHelper.keepAwakeEnabledKey: "false",
        ])
        // As at the start of a real one, before a second assistant can be added.
        ProviderProfiles.ensureMigrated()
        var first = AssistantRegistry.newRecord(name: "default", displayName: name, generation: main)
        first.bot.current = AssistantRegistry.digest(.bot, HostContractPairing.token)
        var second = AssistantRegistry.newRecord(name: "work", displayName: "Work", generation: work)
        var third = AssistantRegistry.newRecord(name: "lab", displayName: "Lab", generation: lab)
        second.autostart = false
        third.autostart = false
        var document = AssistantRegistry.Document(version: 1, records: [first, second, third])
        try MachineDirectory.assign(&document)
        document.directory?.number = 31
        try AssistantRegistry.withLock(.live) { current in
            guard first.bot.current != nil, current == nil else { throw MachineDirectory.Failure.unavailable }
            current = document
        }
        let folder = AssistantProfile.extraDataRoot("work")
        try PrivateStorage.ensureDirectory(folder)
        let file = folder.appendingPathComponent("instance.lock")
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0, close(fd) == 0, try PhonePrivateFile.info(file)?.st_size == 0,
              try PhoneEnrollmentOwners.held(file) == nil else { throw MachineDirectory.Failure.unavailable }
        return try MachineDirectory().status()
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              ["i", "l", "q", "I", "L", "Q"].contains(String(cString: n.objCType)) else { return nil }
        return n as? Int
    }

    private static func flag(_ value: Any?, _ expected: Bool) -> Bool {
        guard let n = value as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID() && n.boolValue == expected
    }

    private static func owns(_ child: Child, _ reply: Object) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard child.process.isRunning, child.pid > 1, integer(reply["pid"]) == Int(child.pid),
              ProcessIdentity.executable(child.pid) == HostContractLab.selfPath,
              proc_pidinfo(child.pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_ppid == UInt32(getpid()), info.pbi_start_tvsec > 0,
              integer(reply["start_time"]) == Int(info.pbi_start_tvsec),
              let owner = reply["owner"] as? Object, owner["kind"] as? String == "host",
              owner["nonce"] as? String == nonce, integer(reply["image"]) == 1,
              let instance = reply["instance_id"] as? String, HostContext.isInstanceID(instance),
              reply["data_root"] as? String == StoragePaths.dataRoot.path else { return false }
        return true
    }

    private static func admitted(_ reply: Object) -> Bool {
        guard integer(reply["host_api"]) == 1, reply["mode"] as? String == "full",
              reply["admission"] as? String == "open", let facts = reply["assistants"] as? Object,
              flag(facts["registry"], true), flag(facts["has_extras"], true), integer(facts["runner_api"]) == 1,
              facts["main_generation"] as? String == main,
              let channels = reply["channels"] as? Object, flag(channels["telegram"], true),
              let display = reply["display"] as? Object, display["assistant_name"] as? String == name,
              display["model"] as? String == model, let task = reply["task"] as? Object,
              flag(task["active"], false), HostActivityReading(reply)?.idle(after: 0) == true,
              reply["capabilities"] as? [String] == SetupAPICore.capabilities else { return false }
        return true
    }

    private struct Reading {
        let status: Object
        let requested: ContinuousClock.Instant
    }

    private struct Probe {
        let child: Child
        var failure = ""

        // After startup only an omitted opt-in sample is retryable. Each
        // request has its own age, retained through the final roster check.
        mutating func read(baseline: Object? = nil, api: Any? = nil, requireSample: Bool = false) -> Reading? {
            var request: Object = ["type": "host_status"]
            if let api { request["display_activity_api"] = api }
            let deadline = ContinuousClock.now + (baseline == nil ? .seconds(90) : .seconds(15))
            repeat {
                guard child.process.isRunning else { failure = "child exited"; return nil }
                let requested = ContinuousClock.now
                guard let reply = HostContractLab.request(request, reply: "host_status_result", timeout: 2) else {
                    failure = "socket unavailable"
                    if baseline != nil { return nil }
                    usleep(50_000)
                    continue
                }
                guard owns(child, reply) else { failure = "owner mismatch"; return nil }
                guard requireSample || reply["display_activity"] == nil else { failure = "unexpected sample"; return nil }
                if let baseline {
                    guard reply["instance_id"] as? String == baseline["instance_id"] as? String,
                          HostActivityReading(reply) == HostActivityReading(baseline),
                          Set(reply.keys).subtracting(["display_activity"]) == Set(baseline.keys)
                    else { failure = "main status changed"; return nil }
                }
                if !admitted(reply) {
                    failure = "full admission unavailable"
                    if baseline != nil { return nil }
                } else if requireSample && reply["display_activity"] == nil {
                    failure = "sample unavailable"
                } else {
                    return Reading(status: reply, requested: requested)
                }
                usleep(50_000)
            } while ContinuousClock.now < deadline
            return nil
        }
    }

    static func run(_ log: HostCheckLog) {
        let env = ProcessInfo.processInfo.environment
        let home = env["HOME"] ?? ""
        let allowed = isolated(env, home: home)
        log.check("AS01 private development image and guarded environment", allowed)
        guard allowed else { return }
        let clean = fresh(home)
        log.check("AS02 fresh private roots and main socket location", clean)
        guard clean else { return }

        let polls = LockedCounter(), unexpected = LockedCounter()
        let server = LoopbackHTTP.start { request in
            guard request.contains(" /bot" + HostContractPairing.token + "/") else {
                unexpected.increment()
                return (404, "{}")
            }
            if request.contains("/getUpdates") {
                polls.increment()
                return (200, #"{"ok":true,"result":[]}"#)
            }
            if request.contains("/getMe") {
                return (200, #"{"ok":true,"result":{"id":123456789,"is_bot":true,"first_name":"Clover"}}"#)
            }
            return (200, #"{"ok":true,"result":true}"#)
        }
        log.check("AS03 loopback Telegram stand-in starts", server != nil)
        guard let server else { return }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"
        let roster = try? seed(base)
        log.check("AS04 checked registry has revision 31 and all three fixed identities in order",
                  roster?.revision == 31 && roster?.members.map(\.id) == ["default", "work", "lab"]
                  && roster?.members.map(\.generation) == [main, work, lab]
                  && roster?.members.map(\.name) == [name, "Work", "Lab"])
        guard let roster, log.failures == 0 else { return }
        let workID = DirectoryIdentity(profile: "work", generation: work, main: main, name: "Work")
        let labID = DirectoryIdentity(profile: "lab", generation: lab, main: main, name: "Lab")
        log.check("AS05 unlocked private instance reports off",
                  DirectoryActivity.extra(workID, executable: HostContractLab.selfPath) == .off)
        log.check("AS06 missing instance evidence reports unknown",
                  absent(labID.data.path) && DirectoryActivity.extra(labID, executable: HostContractLab.selfPath) == .unknown)
        guard log.failures == 0 else { return }

        let child = HostContractDaemon.start([
            HostContext.featuresKey: "runner_v1,unified_updates,host_api_max=1",
            "BRIGLIA_TELEGRAM_API_BASE": base + "/bot",
            "BRIGLIA_IGNORE_LEGACY_SETUP_FLAG": "1",
            "BRIGLIA_PYTHON_TEST_NO_HOMEBREW": "1",
            "BRIGLIA_RUNTIME_STARTUP_PACKS": "0", "BRIGLIA_RUNTIME_STARTUP_PYTHON": "0",
            "XDG_STATE_HOME": home + "/.local/state", "XDG_CACHE_HOME": home + "/.cache",
            PhoneExperiment.key: "0", Prefs.testSuitePrefixKey: ProcessInfo.processInfo.processName + "-",
            LandingZone.testRootKey: StoragePaths.dataRoot.path + "/landing",
            TruncationService.testSpillRootKey: StoragePaths.dataRoot.path + "/spill",
        ], hosted: nonce)
        defer { child.kill9() }
        exercise(child, roster: roster, polls: polls, unexpected: unexpected, log: log)
    }

    private static func exercise(_ child: Child, roster: MachineDirectory.Roster, polls: LockedCounter,
                                 unexpected: LockedCounter, log: HostCheckLog) {
        let launched = child.process.isRunning && child.pid > 1
            && child.process.executableURL?.path == HostContractLab.selfPath
            && ProcessIdentity.executable(child.pid) == HostContractLab.selfPath
        log.check("AS07 private daemon child launches", launched)
        guard launched else { return }
        var probe = Probe(child: child)
        let first = probe.read()?.status
        log.check("AS08 hosted child admits full mode with idle main and ordinary status", first != nil, probe.failure)
        guard let first, let instance = first["instance_id"] as? String else { return }
        log.check("AS09 empty Telegram polling reaches loopback", HostContractLab.waitUntil(15) { polls.value > 0 })

        let legacy = probe.read(baseline: first)
        log.check("AS10 legacy status preserves main and omits the sample", legacy != nil, probe.failure)
        let rejected = probe.read(baseline: first, api: true)
        log.check("AS11 boolean opt-in preserves main and omits the sample", rejected != nil, probe.failure)
        let reading = probe.read(baseline: first, api: 1, requireSample: true)
        log.check("AS12 integer opt-in returns evidence from the same full idle owner", reading != nil, probe.failure)
        if let reading {
            let sample = reading.status["display_activity"] as? Object ?? [:]
            log.check("AS13 exact display fields and integer schema one",
                      Set(sample.keys) == ["schema", "main_generation", "revision", "extras"] && integer(sample["schema"]) == 1)
            log.check("AS14 main generation and integer revision match the complete roster",
                      sample["main_generation"] as? String == main && integer(sample["revision"]) == 31
                      && (try? MachineDirectory().status()) == roster)
            let rows = sample["extras"] as? [[String: String]] ?? []
            log.check("AS15 exactly two extras with only identity and state fields",
                      rows.count == 2 && rows.allSatisfy { Set($0.keys) == ["id", "generation", "state"] })
            log.check("AS16 every extra matches its ordered roster identity",
                      rows.compactMap { $0["id"] } == roster.members.dropFirst().map(\.id)
                      && rows.compactMap { $0["generation"] } == roster.members.dropFirst().map(\.generation))
            log.check("AS17 ordered states are off and unknown", rows.compactMap { $0["state"] } == ["off", "unknown"])
            log.check("AS18 evidence is fresh from the original status request",
                      ContinuousClock.now <= reading.requested + .milliseconds(2500))
        }

        let ordinary = probe.read(baseline: first)
        log.check("AS19 subsequent ordinary status preserves main and omits the sample", ordinary != nil, probe.failure)
        guard ordinary != nil else { return }
        let attempt = "activity-socket-stop"
        let quit = HostContractLab.quit(attempt: attempt, seq: 1, instance: instance, condition: "confirmed")
        log.check("AS20 owner accepts its confirmed stop", quit?["decision"] as? String == "accepted"
                  && quit?["attempt"] as? String == attempt && integer(quit?["seq"]) == 1)
        let code = child.wait(40)
        log.check("AS21 child joins with a normal zero exit", code == 0 && child.process.terminationReason == .exit)
        let exit = HostContractDaemon.exitRecord()
        let intent = HostContractDaemon.intent()
        log.check("AS22 exit records this launch and stop", exit?["reason"] as? String == "stop"
                  && exit?["nonce"] as? String == nonce && exit?["instance_id"] as? String == instance
                  && integer(exit?["image"]) == 1 && exit?["request_id"] as? String == attempt
                  && intent?.desired == HostIntent.stopped && intent?.requestID == attempt)
        log.check("AS23 loopback received only Telegram traffic and no model requests", polls.value > 0 && unexpected.value == 0)
        log.check("AS24 socket and lease are released with the roster unchanged",
                  absent(AppChatSocketServer.socketURL.path) && UnleasedInstances.probe(StoragePaths.dataRoot) == .free
                  && (try? MachineDirectory().status()) == roster)
    }
}
#endif
