import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// `setup-api telegram-pair`: the session's steps over stand-ins for
/// Telegram, the real lease and the real settings commit; then the child
/// process itself.
enum HostContractPairing {
    static let token = "123456789:SYNTHETIC_pairing_token_AAEyyyyyyyyyyyyyy"

    @MainActor
    final class Lab {
        var out: [[String: Any]] = []
        var applied: [[String: Any]] = []
        var scans = 0
        var found: MenuTelegramScan = .waiting
        var tokenOK = true
        let pairing = MenuPairingLease()

        func session(waitSeconds: Double = 2) -> TelegramPairSession {
            let seams = TelegramPairSession.Seams(
                probe: { _ in self.tokenOK ? ["ok": true, "bot_username": "lab_bot"] : ["ok": false, "reason": "Telegram refused this token"] },
                scan: { _, _ in self.scans += 1; return self.found },
                chatProbe: { _, _ in SetupAPICore.TelegramChatProbe() },
                apply: { request in
                    self.applied.append(request)
                    return await MenuSettings.apply(request, checkpoint: {}, origin: "telegram-pair")
                },
                leaseBegin: { self.pairing.begin() }, leaseEnd: { self.pairing.end() }, leaseHeld: { self.pairing.held },
                waitSeconds: waitSeconds, scanEverySeconds: 0.05)
            return TelegramPairSession(seams: seams) { self.out.append($0) }
        }

        func last() -> [String: Any] { out.last ?? [:] }
        func wait(_ seconds: Double, _ condition: @escaping @MainActor () -> Bool) async -> Bool {
            await HostContractLab.waitUntilAsync(seconds, condition)
        }
    }

    static func stored(_ key: String) -> String? { (try? KeychainHelper.strictSnapshot())?[key] }
    static var leaseFree: Bool { UnleasedInstances.probe(StoragePaths.dataRoot) == .free }
    static var receipt: Any? { HostDiscover.reply()["telegram_pair_operation"] }

    @MainActor
    static func run(_ log: HostCheckLog) async {
        StoragePaths.ensureRoots()
        await cancelled(log)
        await confirmed(log)
        child(log)
    }

    @MainActor
    private static func cancelled(_ log: HostCheckLog) async {
        // A bot configured BEFORE this attempt, by other means.
        try? KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: "111:OLD_SYNTHETIC_token_zzzzzzzzzzzzzzzzzzzzzzzz", KeychainHelper.telegramChatIdKey: "7"])
        let lab = Lab()
        var session = lab.session()
        await session.handle(line: "{\"op\":\"wait\"}")
        log.check("TP1 a wait before the token is refused", lab.last()["code"] as? String == "no_token")
        lab.tokenOK = false
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-A\",\"token\":\"\(token)\"}")
        log.check("TP2 a token Telegram refuses takes no lease", lab.last()["ok"] as? Bool == false && lab.last()["code"] as? String == "token_refused" && leaseFree)
        lab.tokenOK = true
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op A\",\"token\":\"\(token)\"}")
        log.check("TP3 an operation id that is not one is refused", lab.last()["code"] as? String == "invalid_operation" && leaseFree)
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-A\",\"token\":\"\(token)\"}")
        log.check("TP4 an accepted token answers the bot's handle and holds the lease as `menu-pairing`",
                  lab.last()["ok"] as? Bool == true && lab.last()["bot"] as? String == "@lab_bot" && lab.pairing.held
                  && InstanceLease.holderLabel() == "menu-pairing")
        await session.handle(line: "{\"op\":\"confirm\"}")
        log.check("TP5 a confirm before anyone was found is refused and saves nothing", lab.last()["code"] as? String == "no_candidate" && lab.applied.isEmpty)
        lab.found = .found(chatId: "4242", name: "Tester (@tester)")
        await session.handle(line: "{\"op\":\"wait\"}")
        let got = await lab.wait(3) { lab.last()["event"] as? String == "candidate" }
        log.check("TP6 a wait answers the person who wrote to the bot", got && lab.last()["name"] as? String == "Tester (@tester)" && lab.last()["user"] as? String == "4242")
        await session.handle(line: "{\"op\":\"cancel\"}")
        log.check("TP7 cancel before the save: nothing is paired, the lease is released, the session is over",
                  lab.last()["cancelled"] as? Bool == true && lab.applied.isEmpty && session.finished && !session.paired && leaseFree
                  && stored(KeychainHelper.telegramChatIdKey) == "7")
        log.check("TP8 the bot that was configured before leaves NO receipt for this attempt (\"configured\" proves nothing)",
                  receipt is NSNull && HostDiscover.reply()["telegram_configured"] as? Bool == true)

        // End of input while a wait is in flight.
        session = lab.session(waitSeconds: 30)
        lab.found = .waiting
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-B\",\"token\":\"\(token)\"}")
        await session.handle(line: "{\"op\":\"wait\"}")
        _ = await lab.wait(2) { lab.scans > 2 }
        await session.end()
        let scansAtEnd = lab.scans
        try? await Task.sleep(nanoseconds: 300_000_000)
        log.check("TP9 end of input during a wait: the scan is drained (no scan afterwards), the lease released, nothing paired",
                  session.finished && lab.scans == scansAtEnd && leaseFree && lab.applied.isEmpty && receipt is NSNull)

        // A wait that finds nobody; "not this one".
        session = lab.session(waitSeconds: 0.3)
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-C\",\"token\":\"\(token)\"}")
        await session.handle(line: "{\"op\":\"wait\"}")
        let timedOut = await lab.wait(3) { lab.last()["event"] as? String == "timeout" }
        lab.found = .found(chatId: "9", name: "Someone else")
        await session.handle(line: "{\"op\":\"wait\"}")
        _ = await lab.wait(3) { lab.last()["user"] as? String == "9" }
        await session.handle(line: "{\"op\":\"wait\"}")          // not this one
        let stillWaiting = await lab.wait(3) { lab.last()["event"] as? String == "timeout" }
        await session.handle(line: "{\"op\":\"confirm\"}")
        log.check("TP10 a wait that finds nobody times out; a second wait after a candidate means \"not this one\", and that one is never confirmed",
                  timedOut && stillWaiting && lab.last()["code"] as? String == "no_candidate" && lab.applied.isEmpty)
        await session.end()

        // A Briglia holds the lease.
        guard case .success(let owner) = InstanceLease.acquire(label: "daemon") else { return log.check("TP11 the lab takes the lease", false) }
        session = lab.session()
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-D\",\"token\":\"\(token)\"}")
        log.check("TP11 with a Briglia running the token step answers `running`", lab.last()["ok"] as? Bool == false && lab.last()["code"] as? String == "running")
        owner.release()
        await session.end()
    }

    @MainActor
    private static func confirmed(_ log: HostCheckLog) async {
        let lab = Lab()
        let session = lab.session()
        lab.found = .found(chatId: "4242", name: "Tester")
        await session.handle(line: "{\"op\":\"token\",\"operation\":\"op-E\",\"token\":\"\(token)\"}")
        await session.handle(line: "{\"op\":\"wait\"}")
        _ = await lab.wait(3) { lab.last()["event"] as? String == "candidate" }
        await session.handle(line: "{\"op\":\"confirm\"}")
        let request = lab.applied.first?["telegram"] as? [String: Any] ?? [:]
        log.check("TP12 confirm saves the bot, the chat and the receipt in ONE settings request, then answers paired",
                  lab.last()["paired"] as? Bool == true && lab.applied.count == 1 && request["token"] as? String == token
                  && request["chat_id"] as? String == "4242" && request["operation"] as? String == "op-E", "\(lab.out)")
        log.check("TP13 the pairing and its receipt are on disk together; the lease is released; the session is over",
                  stored(KeychainHelper.telegramBotTokenKey) == token && stored(KeychainHelper.telegramChatIdKey) == "4242"
                  && stored(KeychainHelper.telegramPairOperationKey) == "op-E" && receipt as? String == "op-E" && leaseFree && session.finished && session.paired)
        await session.handle(line: "{\"op\":\"cancel\"}")
        log.check("TP14 a cancel after the save changes nothing: the pairing and its receipt stay", receipt as? String == "op-E" && lab.last()["paired"] as? Bool == true)

        // The receipt lives in the same batch as the bot and the chat.
        let (change, _) = await SettingsCapture.prepare(origin: "selftest", label: "Telegram", acceptPending: true) {
            await SetupAPICore.apply(["telegram": ["token": token, "chat_id": "5", "operation": "op-F"]], ownsLease: true)
        }
        log.check("TP15 one prepared change carries the token, the chat and the receipt",
                  change?.touchedKeys.isSuperset(of: [KeychainHelper.telegramChatIdKey, KeychainHelper.telegramPairOperationKey]) == true
                  && stored(KeychainHelper.telegramPairOperationKey) == "op-E")
        // A pairing saved any other way clears an older receipt with it.
        let plain = await MenuSettings.apply(["telegram": ["token": token, "chat_id": "6"]], checkpoint: {}, origin: "selftest")
        log.check("TP16 a pairing saved without a session clears the older receipt in the same save",
                  plain["ok"] as? Bool == true && stored(KeychainHelper.telegramChatIdKey) == "6" && receipt is NSNull)
    }

    /// The real child, with the development stand-in for Telegram.
    private static func child(_ log: HostCheckLog) {
        let environment = HostContractLab.childEnvironment([TelegramPairSession.fakeKey: "1"])
        let arguments = [HostContractLab.selfPath, "setup-api", "telegram-pair"]
        try? KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: String?.none, KeychainHelper.telegramChatIdKey: String?.none,
                                       KeychainHelper.telegramPairOperationKey: String?.none])
        let tokenLine = "{\"op\":\"token\",\"operation\":\"op-G\",\"token\":\"\(token)\"}"

        // SIGTERM after the token.
        var process = HostContractLab.Child(arguments, environment: environment)
        _ = process.start()
        process.send(tokenLine)
        let held = HostContractLab.waitUntil(20) { InstanceLease.holderLabel() == "menu-pairing" && !leaseFree }
        kill(process.pid, SIGTERM)
        let termed = process.wait(15)
        log.check("TC1 SIGTERM before the save: the child ends (143), the lease is released, nothing is paired",
                  held && termed == 143 && leaseFree && stored(KeychainHelper.telegramBotTokenKey) == nil && receipt is NSNull, process.text)

        // End of input after the token (the caller died).
        process = HostContractLab.Child(arguments, environment: environment)
        _ = process.start()
        process.send(tokenLine)
        _ = HostContractLab.waitUntil(20) { !leaseFree }
        process.closeInput()
        let eof = process.wait(15)
        log.check("TC2 end of input: the child ends by itself (0), the lease is released, nothing is paired",
                  eof == 0 && leaseFree && stored(KeychainHelper.telegramBotTokenKey) == nil, process.text)

        // The whole dialogue.
        process = HostContractLab.Child(arguments, environment: environment)
        _ = process.start()
        process.send(tokenLine)
        process.send("{\"op\":\"wait\"}")
        let candidate = HostContractLab.waitUntil(20) { process.text.contains("\"event\":\"candidate\"") }
        process.send("{\"op\":\"confirm\"}")
        let done = process.wait(30)
        log.check("TC3 the dialogue on stdin and stdout pairs, with the receipt, and the child exits 0 with the lease released",
                  candidate && done == 0 && process.text.contains("\"paired\":true") && stored(KeychainHelper.telegramChatIdKey) == "4242"
                  && receipt as? String == "op-G" && leaseFree, process.text)
        log.check("TC4 the token is never in the child's output", !process.text.contains(token))

        // SIGTERM after the save.
        process = HostContractLab.Child(arguments, environment: environment)
        _ = process.start()
        process.send("{\"op\":\"token\",\"operation\":\"op-H\",\"token\":\"\(token)\"}")
        process.send("{\"op\":\"wait\"}")
        _ = HostContractLab.waitUntil(20) { process.text.contains("\"event\":\"candidate\"") }
        process.send("{\"op\":\"confirm\"}")
        _ = HostContractLab.waitUntil(20) { process.text.contains("\"paired\":true") }
        kill(process.pid, SIGTERM)
        _ = process.wait(15)
        log.check("TC5 a signal after the save: the pairing is wholly there with its receipt", receipt as? String == "op-H" && leaseFree)
    }
}

/// A real hosted daemon from this binary: the in-place restart, the exit
/// records, signals, the lease, the keep-awake setting.
enum HostContractDaemon {
    static func start(_ extra: [String: String], hosted nonce: String?) -> HostContractLab.Child {
        var environment = HostContractLab.childEnvironment(extra)
        if let nonce {
            environment[HostContext.hostKey] = "mac-app/1"
            environment[HostContext.nonceKey] = nonce
        }
        let child = HostContractLab.Child([HostContractLab.selfPath, "daemon"], environment: environment)
        _ = child.start()
        return child
    }

    static func status(_ timeout: Double = 5) -> [String: Any]? {
        HostContractLab.request(["type": "host_status"], reply: "host_status_result", timeout: timeout)
    }

    static func ready(_ child: HostContractLab.Child, _ seconds: Double = 90) -> [String: Any]? {
        var reply: [String: Any]?
        _ = HostContractLab.waitUntil(seconds) {
            guard child.process.isRunning else { return true }
            reply = status(2)
            return reply?["pid"] as? Int == Int(child.pid)
        }
        return reply?["pid"] as? Int == Int(child.pid) ? reply : nil
    }

    static func exitRecord() -> [String: Any]? { HostContractLab.json(HostFiles.exit) }
    static func intent() -> HostIntent.Record? { HostIntent.read().value }

    static func run(_ log: HostCheckLog) async {
        restartAndQuit(log)
        signalAndInterruptedRestart(log)
        leases(log)
    }

    private static func restartAndQuit(_ log: HostCheckLog) {
        let daemon = start([:], hosted: "lab-nonce-1")
        defer { daemon.kill9() }
        guard let first = ready(daemon) else { return log.check("DA1 a hosted daemon starts and answers host_status", false, daemon.text) }
        let instance = first["instance_id"] as? String ?? ""
        let owner = first["owner"] as? [String: Any] ?? [:]
        log.check("DA1 a hosted daemon answers host_status: kind host, its nonce, image 1, setup mode, the kernel's start time",
                  owner["kind"] as? String == "host" && owner["nonce"] as? String == "lab-nonce-1" && first["image"] as? Int == 1
                  && first["mode"] as? String == "setup" && HostContext.isInstanceID(instance) && first["start_time"] is Int, "\(first)")
        log.check("DA2 a start under a host records no tool folders and leaves no exit record",
                  !FileManager.default.fileExists(atPath: HostFiles.lastPath.path) && exitRecord() == nil)
        keepAwake(log)

        // An attempt closed before the restart.
        let cancel = HostContractLab.request(["type": "quit_cancel", "attempt": "r1", "seq": 500], reply: "quit_cancel_result")
        let closed = HostContractLab.quit(attempt: "r1", seq: 500, instance: instance)
        log.check("DA3 before the restart the cancelled attempt is refused", cancel?["decision"] as? String == "cancelled" && closed?["reason"] as? String == "cancelled")

        // The in-place restart.
        _ = HostContractLab.request(["type": "command", "line": "/restart"], reply: "command_result", timeout: 15)
        var second: [String: Any]?
        let restarted = HostContractLab.waitUntil(90) {
            second = status(2)
            return second?["image"] as? Int == 2
        }
        log.check("DA4 /restart: the same process, the same instance, the same start time, the next image",
                  restarted && second?["pid"] as? Int == Int(daemon.pid) && second?["instance_id"] as? String == instance
                  && second?["start_time"] as? Int == first["start_time"] as? Int && daemon.process.isRunning
                  && (second?["owner"] as? [String: Any])?["kind"] as? String == "host", "\(String(describing: second))\n\(daemon.text.suffix(600))")
        log.check("DA5 the restart's record is gone once the new image runs, and a hosted restart still records no tool folders",
                  exitRecord() == nil && !FileManager.default.fileExists(atPath: HostFiles.lastPath.path))

        // The same attempt across the restart is decided afresh; it ends the daemon.
        let afresh = HostContractLab.quit(attempt: "r1", seq: 500, instance: instance)
        let code = daemon.wait(40)
        let record = exitRecord()
        log.check("DA6 the same attempt sent to the new image is decided afresh (accepted)", afresh?["decision"] as? String == "accepted", "\(String(describing: afresh))")
        log.check("DA7 the daemon ends with exit 0", code == 0, "\(String(describing: code))\n\(daemon.text.suffix(600))")
        log.check("DA8 the intent says stopped with the attempt's id; the exit record says stop, this launch, this instance, image 2, that id and generation",
                  intent()?.desired == "stopped" && intent()?.requestID == "r1" && intent()?.writer == "cli" && intent()?.counter == 1
                  && record?["reason"] as? String == "stop" && record?["nonce"] as? String == "lab-nonce-1" && record?["instance_id"] as? String == instance
                  && record?["image"] as? Int == 2 && record?["request_id"] as? String == "r1" && record?["intent_counter"] as? Int == 1, "\(String(describing: record))")
        log.check("DA9 the lease is free after the exit", UnleasedInstances.probe(StoragePaths.dataRoot) == .free)
    }

    /// The keep-awake setting on the running daemon: saved by another
    /// process, forwarded to the owner, followed at once.
    private static func keepAwake(_ log: HostCheckLog) {
        #if os(macOS)
        let before = status()?["keep_awake"] as? [String: Any] ?? [:]
        log.check("DK1 the daemon keeps the computer awake: wanted, held, confirmed by the system",
                  before["wanted"] as? Bool == true && before["held"] as? Bool == true && before["confirmed"] as? String == "yes", "\(before)")
        let apply = HostContractLab.run([HostContractLab.selfPath, "setup-api", "apply"], environment: HostContractLab.childEnvironment(),
                                        input: "{\"keep_awake\":{\"enabled\":false}}", timeout: 60)
        let reply = HostContractLab.lastJSONLine(apply.output)
        var after: [String: Any] = [:]
        let off = HostContractLab.waitUntil(8) {
            after = status()?["keep_awake"] as? [String: Any] ?? [:]
            return after["held"] as? Bool == false
        }
        log.check("DK2 `setup-api apply` turns it off on the running daemon: applied by the owner, released, and the system no longer lists it",
                  reply?["ok"] as? Bool == true && (reply?["applied"] as? [String]) == ["keep_awake"] && off && after["wanted"] as? Bool == false
                  && after["confirmed"] as? String == "no", "\(apply.output) \(after)")
        log.check("DK3 discover reports the saved choice", HostDiscover.reply()["keep_awake"] as? Bool == false)
        _ = HostContractLab.run([HostContractLab.selfPath, "setup-api", "apply"], environment: HostContractLab.childEnvironment(),
                                input: "{\"keep_awake\":{\"enabled\":\"default\"}}", timeout: 60)
        let on = HostContractLab.waitUntil(8) { (status()?["keep_awake"] as? [String: Any])?["confirmed"] as? String == "yes" }
        log.check("DK4 back to the default (on): held and confirmed again", on)
        #endif
    }

    private static func signalAndInterruptedRestart(_ log: HostCheckLog) {
        let before = try? Data(contentsOf: HostFiles.intent)
        var daemon = start([:], hosted: "lab-nonce-2")
        guard ready(daemon) != nil else { daemon.kill9(); return log.check("DS1 the daemon starts again", false, daemon.text) }
        kill(daemon.pid, SIGTERM)
        let code = daemon.wait(40)
        let record = exitRecord()
        log.check("DS1 a SIGTERM ends it with an exit record `signal` of this launch, and never touches the intent",
                  code == 0 && record?["reason"] as? String == "signal" && record?["nonce"] as? String == "lab-nonce-2"
                  && (try? Data(contentsOf: HostFiles.intent)) == before && before != nil, "\(String(describing: code)) \(String(describing: record))")

        daemon = start([HostReexecSeam.failKey: "1"], hosted: "lab-nonce-3")
        guard ready(daemon) != nil else { daemon.kill9(); return log.check("DS2 the daemon starts again", false, daemon.text) }
        _ = HostContractLab.request(["type": "command", "line": "/restart"], reply: "command_result", timeout: 15)
        let ended = daemon.wait(60)
        let left = exitRecord()
        log.check("DS2 a restart whose exec fails leaves the record `reexec` behind: the restart was interrupted",
                  ended != nil && ended != 0 && left?["reason"] as? String == "reexec" && left?["nonce"] as? String == "lab-nonce-3"
                  && left?["image"] as? Int == 1, "\(String(describing: ended)) \(String(describing: left))")
    }

    private static func leases(_ log: HostCheckLog) {
        unlink(HostFiles.exit.path)
        unlink(HostFiles.intent.path)
        // A Briglia without a host holds the lease.
        let terminal = start(["PATH": "/opt/lab-tools/bin:relative:" + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")], hosted: nil)
        defer { terminal.kill9() }
        guard let first = ready(terminal) else { return log.check("DL1 a daemon without a host starts", false, terminal.text) }
        let path = HostContractLab.json(HostFiles.lastPath)
        log.check("DL1 a daemon without a host says terminal_daemon and records its cleaned tool folders",
                  (first["owner"] as? [String: Any])?["kind"] as? String == "terminal_daemon" && (first["owner"] as? [String: Any])?["nonce"] is NSNull
                  && (path?["entries"] as? [String])?.first == "/opt/lab-tools/bin" && (path?["entries"] as? [String])?.contains("relative") == false
                  && (path?["dropped"] as? Int ?? 0) >= 1, "\(String(describing: path))")
        let hosted = start([:], hosted: "lab-nonce-4")
        let refused = hosted.wait(30)
        let held = exitRecord()
        log.check("DL2 a hosted start that finds another Briglia on the lease ends with the exit record `lease_held`",
                  refused == 1 && held?["reason"] as? String == "lease_held" && held?["nonce"] as? String == "lab-nonce-4", "\(String(describing: refused)) \(hosted.text)")
        let quit = HostContractLab.quit(attempt: "t1", seq: 900, instance: first["instance_id"] as? String ?? "")
        let code = terminal.wait(40)
        log.check("DL3 the Briglia without a host honours quit: exit 0, no intent written, no exit record of its own",
                  quit?["decision"] as? String == "accepted" && code == 0 && !FileManager.default.fileExists(atPath: HostFiles.intent.path)
                  && exitRecord()?["reason"] as? String == "lease_held", "\(String(describing: quit)) \(String(describing: code))")

        // The menu's pairing step holds the lease.
        guard case .success(let pairing) = InstanceLease.acquire(label: "menu-pairing") else { return log.check("DL4 the lab takes the lease", false) }
        let waiting = start([:], hosted: "lab-nonce-5")
        let kept = waiting.wait(30)
        pairing.release()
        log.check("DL4 a hosted start during the menu's Telegram pairing ends 75 with the exit record `pairing_wait`",
                  kept == 75 && exitRecord()?["reason"] as? String == "pairing_wait" && exitRecord()?["nonce"] as? String == "lab-nonce-5", "\(String(describing: kept))")
    }
}

/// The supervisor for other assistants and an assistant's in-place restart.
/// A stand-in assistant (this binary in a role) starts the supervisor, then
/// replaces itself with `execv` as `/restart` and `/upgrade` do, and the new
/// image runs the restart clean-up the chat and the daemon run at entry.
enum HostContractSupervisor {
    static func run(_ log: HostCheckLog) {
        let shared = AssistantRegistry.Paths.live.root
        for (mode, label) in [("legacy", "started as a direct child and not spared (the fault, reproduced)"),
                              ("direct-spared", "started as a direct child but holding the supervisor's lock (the second line)"),
                              ("independent", "started independent (the correction)")] {
            let environment = HostContractLab.childEnvironment([AssistantProfile.experimentalKey: "1", HostContext.hostKey: "mac-app/1",
                                                                HostContext.nonceKey: "sup-nonce", "BRIGLIA_HOST_CONTRACT_REPORT": shared.path + "-report-\(mode)"])
            let result = HostContractLab.run([HostContractLab.selfPath, "__host-contract-selftest", "--role", "assistant", mode],
                                             environment: environment, timeout: 90)
            let report = HostContractLab.json(URL(fileURLWithPath: shared.path + "-report-\(mode)")) ?? [:]
            let pid = Int32(report["supervisor"] as? Int ?? 0)
            let aliveAfter = report["alive_after_sweep"] as? Bool
            let parent = report["supervisor_parent"] as? Int
            let environmentClean = report["supervisor_environment_clean"] as? Bool
            switch mode {
            case "legacy":
                log.check("SV1 \(label): an ordinary in-place restart of the assistant ends the supervisor",
                          pid > 1 && aliveAfter == false && report["same_process"] as? Bool == true, "\(report)\n\(result.output.suffix(500))")
            case "direct-spared":
                log.check("SV2 \(label): the clean-up leaves it running",
                          pid > 1 && aliveAfter == true && parent != 1 && report["spared"] as? Int == Int(pid), "\(report)\n\(result.output.suffix(500))")
            default:
                log.check("SV3 \(label): its parent is not the assistant, and it survives the assistant's in-place restart (the path of /restart and /upgrade)",
                          pid > 1 && aliveAfter == true && parent != report["assistant"] as? Int && parent != nil, "\(report)\n\(result.output.suffix(500))")
                log.check("SV4 the independent supervisor inherits none of the host and instance variables", environmentClean == true, "\(report)")
            }
            // The lab's own clean-up: the supervisor is the lab's to end.
            if pid > 1, HostContractLab.alive(pid) {
                kill(pid, SIGTERM)
                _ = HostContractLab.waitUntil(10) { !HostContractLab.alive(pid) }
                if HostContractLab.alive(pid) { kill(pid, SIGKILL) }
            }
            _ = HostContractLab.waitUntil(5) { LeftoverChildSweep.supervisorPid() == nil }
        }
    }
}

/// Stand-in roles for the lab's child processes.
enum HostContractRoles {
    static func run(_ role: String, _ arguments: [String]) async {
        switch role {
        case "assistant": assistant(arguments.first ?? "independent")
        case "after-exec": afterExec(arguments)
        default: Foundation.exit(64)
        }
    }

    static var reportPath: String { ProcessInfo.processInfo.environment["BRIGLIA_HOST_CONTRACT_REPORT"] ?? "/dev/null" }

    /// Starts the supervisor as the assistants page does (or, for the
    /// controls, as a direct child), waits until it holds its lock, then
    /// replaces itself in place.
    private static func assistant(_ mode: String) {
        HostContext.adopt(headless: true)
        AssistantControl.executableOverride = HostContractLab.selfPath
        let paths = AssistantRegistry.Paths.live
        try? PrivateStorage.ensureDirectory(paths.root, mode: 0o700)
        if mode == "independent" {
            do { try AssistantControl.spawnSupervisor(registryPaths: paths) } catch { print("✖ \(error)"); Foundation.exit(1) }
        } else {
            // As it was: a direct child through the setsid trampoline, with
            // this process's whole environment.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: HostContractLab.selfPath)
            p.arguments = ["__setsid-exec", "--", HostContractLab.selfPath, "daemon", "--all", "--extras-only"]
            var environment = ProcessInfo.processInfo.environment
            environment[AssistantProfile.experimentalKey] = "1"
            p.environment = environment
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { Foundation.exit(1) }
        }
        var supervisor: Int32 = 0
        _ = HostContractLab.waitUntil(30) {
            supervisor = LeftoverChildSweep.supervisorPid() ?? 0
            return supervisor > 1
        }
        guard supervisor > 1 else { print("✖ no supervisor took its lock"); Foundation.exit(1) }
        HostContext.prepareForReexec()
        let argv = [HostContractLab.selfPath, "__host-contract-selftest", "--role", "after-exec", mode, "\(supervisor)", "\(getpid())"]
        var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cargs.append(nil)
        execv(HostContractLab.selfPath, cargs)
        Foundation.exit(127)
    }

    /// The new image: what `TerminalSession` runs first after an in-place
    /// restart, then the report.
    private static func afterExec(_ arguments: [String]) {
        guard arguments.count == 3, let supervisor = Int32(arguments[1]), let old = Int32(arguments[2]) else { Foundation.exit(64) }
        let mode = arguments[0]
        let table = LeftoverChildSweep.snapshot() ?? []
        let parent = table.first { $0.pid == supervisor }?.ppid
        let spared = LeftoverChildSweep.supervisorPid()
        if mode == "legacy" { LeftoverChildSweep.run(sparing: nil, log: { _ in }) } else { LeftoverChildSweep.run(log: { _ in }) }
        usleep(300_000)
        var report: [String: Any] = [
            "assistant": Int(getpid()), "same_process": old == getpid(), "supervisor": Int(supervisor),
            "alive_after_sweep": HostContractLab.alive(supervisor), "supervisor_parent": parent.map { Int($0) } ?? -1,
            "spared": spared.map { Int($0) } ?? 0,
        ]
        report["supervisor_environment_clean"] = environmentClean(of: supervisor)
        if let data = try? JSONSerialization.data(withJSONObject: report) { try? data.write(to: URL(fileURLWithPath: reportPath)) }
        Foundation.exit(0)
    }

    /// Whether the process's start environment carries none of the host and
    /// instance variables (nil: it cannot be read here).
    static func environmentClean(of pid: Int32) -> Any {
        #if os(macOS)
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return NSNull() }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return NSNull() }
        let text = String(decoding: buffer.prefix(size).map { $0 == 0 ? UInt8(10) : $0 }, as: UTF8.self)
        return !HostContext.allKeys.contains { text.contains("\n\($0)=") }
        #else
        guard let data = FileManager.default.contents(atPath: "/proc/\(pid)/environ") else { return NSNull() }
        let text = "\n" + String(decoding: data.map { $0 == 0 ? UInt8(10) : $0 }, as: UTF8.self)
        return !HostContext.allKeys.contains { text.contains("\n\($0)=") }
        #endif
    }
}
