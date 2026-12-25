import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// `host_status`, `quit` and `quit_cancel` over the real app socket of a
/// real conversation manager in this process, the exit record, and the
/// recorded tool folders.
enum HostContractSocket {
    @MainActor
    static func run(_ log: HostCheckLog) async {
        StoragePaths.ensureRoots()
        FileDescriptionsStore._testStoreURL = StoragePaths.dataRoot.appendingPathComponent("test-file-descriptions.json")
        // The phone link of the lab: loopback addresses only (nothing
        // listens there; a pairing code needs no relay to be made).
        var link = PhoneLinkService.Configuration()
        link.endpoint = { try? RelayEndpoint(loopback: $0) }
        ConversationManager.phoneLinkConfigurationForTesting = link
        ConversationManager.phonePairingRelaysForTesting = ["ws://127.0.0.1:9"]
        var shutdowns = 0
        HostQuit.shutdownHandler = { shutdowns += 1 }
        var restarts = 0
        UpgradeService.restartInterceptForTesting = {
            restarts += 1
            print("✖ QS16 an in-place restart was reached after an accepted quit")
        }
        let instance = HostContext.newInstanceID()
        HostContext.setForTesting(HostContractLab.hostedState(nonce: "nonce-socket", instance: instance))

        let manager = ConversationManager()
        let server = AppChatSocketServer()
        server.start(manager: manager)
        defer { server.stop() }

        await status(log, manager: manager, instance: instance)
        await unflagged(log)
        await quitRows(log, manager: manager, instance: instance, shutdowns: { shutdowns }, restarts: { restarts })
        await afterAcceptance(log, manager: manager, instance: instance)
        exitRecords(log, manager: manager)
        lastPath(log)
        HostContext.setForTesting(HostContractLab.hostedState(nonce: "nonce-socket", instance: instance))
        await restartInFlight(log, manager: manager, instance: instance, shutdowns: { shutdowns }, restarts: { restarts })
        await pageStopOverlaps(log, manager: manager, instance: instance, shutdowns: { shutdowns }, restarts: { restarts })
        await signalDuringDelivery(log, manager: manager, shutdowns: { shutdowns })
        await savesAndTheTeardown(log, manager: manager, instance: instance)
        await answersAskedAgain(log, manager: manager, instance: instance, shutdowns: { shutdowns })
        await ownExitAndPhone(log, manager: manager, instance: instance)
        await wordsUnderTheApp(log)
        await HostContractRound6.socket(log, manager: manager, instance: instance)
        await teardownAndLateStop(log, manager: manager, instance: instance)
        HostQuit.shutdownHandler = { shutdowns += 1 }
        HostQuit.shared.resetForTesting()
        await activity(log, manager: manager)
        await updates(log, manager: manager)
        #if os(macOS)
        if adaCLIVersion.hasSuffix("-dev") { checkSignedParent(log) }
        #endif
        HostContext.setForTesting(nil)
    }

    /// Off the main actor: the server answers on it.
    static func ask(_ object: [String: Any], reply: String) async -> [String: Any]? {
        await Task.detached { HostContractLab.request(object, reply: reply) }.value
    }

    static func quit(_ attempt: String, _ seq: Int, _ instance: String, intent: String = "stop", condition: String = "idle") async -> [String: Any]? {
        await Task.detached { HostContractLab.quit(attempt: attempt, seq: seq, instance: instance, intent: intent, condition: condition) }.value
    }

    @MainActor
    static func reset(_ manager: ConversationManager) {
        HostQuit.shared.resetForTesting()
        manager.upgradeWorkerClosing = false
        manager.upgradeShutdown.exiting = false
        manager.resumeAdmission()
        manager.archiveExitPending = false
        manager.phoneExitPending = false
        manager.activeRunId = nil
        unlink(HostFiles.intent.path)
        unlink(HostFiles.exit.path)
    }

    @MainActor
    private static func status(_ log: HostCheckLog, manager: ConversationManager, instance: String) async {
        let started = Date()
        let reply = await ask(["type": "host_status"], reply: "host_status_result")
        let took = Date().timeIntervalSince(started)
        guard let reply else { return log.check("HS1 host_status answers on a new connection", false) }
        log.check("HS1 host_status answers on a new connection, in well under 2 s", took < 2, "\(took)")
        log.check("HS1a activity has exactly four typed fields and starts idle with zero turns",
                  HostActivityReading(reply)?.idle(after: 0) == true)
        let owner = reply["owner"] as? [String: Any] ?? [:]
        let channels = reply["channels"] as? [String: Any] ?? [:]
        let pairing = channels["pairing"] as? [String: Any] ?? [:]
        log.check("HS2 who it is: api 1, version, sequence, instance, image 1, pid, the kernel's start time, the data root",
                  reply["host_api"] as? Int == 1 && reply["version"] as? String == adaCLIVersion && reply["sequence"] as? Int == adaCLIReleaseSequence
                  && reply["instance_id"] as? String == instance && reply["image"] as? Int == 1 && reply["pid"] as? Int == Int(getpid())
                  && (reply["start_time"] as? Int).map { $0 > 1_600_000_000 && $0 <= Int(Date().timeIntervalSince1970) } == true
                  && reply["start_time"] as? Int == HostStatus.processStartTime()
                  && reply["data_root"] as? String == StoragePaths.dataRoot.path, "\(reply)")
        log.check("HS3 a hosted owner says kind host and its nonce", owner["kind"] as? String == "host" && owner["nonce"] as? String == "nonce-socket" && owner["tty"] is Bool)
        log.check("HS4 mode, task, admission and the intent generation (0: no intent yet)",
                  ["setup", "full"].contains(reply["mode"] as? String ?? "") && (reply["task"] as? [String: Any])?["active"] as? Bool == false
                  && reply["admission"] as? String == "open" && reply["intent_counter"] as? Int == 0)
        log.check("HS5 channels: Telegram not configured, no phone, the two switches, no open code",
                  channels["telegram"] as? Bool == false && channels["phones_paired"] as? Int == 0 && channels["phone_switch_saved"] is Bool
                  && channels["phone_switch_running"] is Bool && pairing["open"] as? Bool == false && pairing["serial"] as? Int == 0
                  && pairing["expires_at"] is NSNull, "\(channels)")
        let keep = reply["keep_awake"] as? [String: Any] ?? [:]
        log.check("HS6 keep-awake: wanted, held and the read-back", keep["wanted"] is Bool && keep["held"] is Bool
                  && ["yes", "no", "unknown"].contains(keep["confirmed"] as? String ?? ""))
        let assistants = reply["assistants"] as? [String: Any] ?? [:]
        log.check("host_status exposes local runner support without an owner capability or synthetic generation",
                  assistants["runner_api"] as? Int == 1 && assistants["has_extras"] as? Bool == false
                  && assistants["main_generation"] == nil && assistants["owner"] == nil)
        let display = reply["display"] as? [String: Any] ?? [:]
        let email = reply["email"] as? [String: Any] ?? [:]
        log.check("HS7 assistants, the display block and the email block",
                  assistants["registry"] as? Bool == false && assistants["supervisor"] as? Bool == false
                  && display["assistant_name"] as? String == AssistantName.defaultName && display["provider"] is NSNull && display["telegram_bot"] is NSNull
                  && (display["phones"] as? [String]) == [] && email["provider"] as? String == "none" && email["agentmail_key_last4"] is NSNull
                  && email["agentmail_inbox"] is NSNull, "\(display) \(email)")

        // A task: the same reading the stop "if idle" decides on.
        manager.activeRunId = UUID()
        let busy = await ask(["type": "host_status"], reply: "host_status_result")
        manager.activeRunId = nil
        log.check("HS8 a task in progress shows as task.active", (busy?["task"] as? [String: Any])?["active"] as? Bool == true)

        // The phone link's current code.
        if PhoneExperiment.isEnabled() {
            switch manager.phonePairingCode() {
            case .failure(let why):
                log.check("HS9 a pairing code can be made in the lab", false, why.text)
            case .success(let code):
                let open = ((await ask(["type": "host_status"], reply: "host_status_result"))?["channels"] as? [String: Any])?["pairing"] as? [String: Any] ?? [:]
                log.check("HS9 an open code shows as open with its serial and its end",
                          open["open"] as? Bool == true && open["serial"] as? Int == code.serial && code.serial > 0
                          && (open["expires_at"] as? Int).map { Int64($0) } == code.expiresAt, "\(open) \(code.serial) \(code.expiresAt)")
                manager.cancelPhonePairing(serial: code.serial)
                let closed = ((await ask(["type": "host_status"], reply: "host_status_result"))?["channels"] as? [String: Any])?["pairing"] as? [String: Any] ?? [:]
                log.check("HS10 a cancelled code is not open any more", closed["open"] as? Bool == false && closed["serial"] as? Int == 0, "\(closed)")
            }
        }

        HostContext.setForTesting(HostContractLab.terminalState(headless: false))
        let chat = await ask(["type": "host_status"], reply: "host_status_result")
        log.check("HS11 a chat in a terminal says kind terminal_chat and no nonce",
                  (chat?["owner"] as? [String: Any])?["kind"] as? String == "terminal_chat" && (chat?["owner"] as? [String: Any])?["nonce"] is NSNull)
        HostContext.setForTesting(HostContractLab.hostedState(nonce: "nonce-socket", instance: instance))
    }

    @MainActor
    private static func quitRows(_ log: HostCheckLog, manager: ConversationManager, instance: String,
                                 shutdowns: () -> Int, restarts: () -> Int) async {
        reset(manager)
        // Requests with a missing or invalid field decide nothing.
        for (label, body) in [("no attempt", ["type": "quit", "seq": 1, "instance_id": instance, "intent": "stop", "condition": "idle"] as [String: Any]),
                              ("no seq", ["type": "quit", "attempt": "a", "instance_id": instance, "intent": "stop", "condition": "idle"]),
                              ("`true` for a seq", ["type": "quit", "attempt": "a", "seq": true, "instance_id": instance, "intent": "stop", "condition": "idle"]),
                              ("a wrong intent", ["type": "quit", "attempt": "a", "seq": 1, "instance_id": instance, "intent": "pause", "condition": "idle"]),
                              ("a wrong condition", ["type": "quit", "attempt": "a", "seq": 1, "instance_id": instance, "intent": "stop", "condition": "now"]),
                              ("a confirmed hand-over", ["type": "quit", "attempt": "a", "seq": 1, "instance_id": instance, "intent": "handover", "condition": "confirmed"]),
                              ("no instance", ["type": "quit", "attempt": "a", "seq": 1, "intent": "stop", "condition": "idle"])] {
            let reply = await ask(body, reply: "error")
            log.check("QS1 a quit with \(label) gets the socket's error and decides nothing",
                      reply != nil && HostQuit.shared.latest == nil && !HostQuit.shared.accepted)
        }

        // A task starts between the look and the press.
        let look = await ask(["type": "host_status"], reply: "host_status_result")
        manager.activeRunId = UUID()
        let pressed = await quit("s1", 1000, instance)
        log.check("QS2 a task that started between the look and the press: refused busy:task, with attempt, seq and reason in the reply; nothing written",
                  (look?["task"] as? [String: Any])?["active"] as? Bool == false && pressed?["decision"] as? String == "refused"
                  && pressed?["reason"] as? String == "busy:task" && pressed?["attempt"] as? String == "s1" && pressed?["seq"] as? Int == 1000
                  && !FileManager.default.fileExists(atPath: HostFiles.intent.path) && !manager.admissionPaused, "\(String(describing: pressed))")
        manager.activeRunId = nil
        let again = await quit("s1", 1000, instance)
        log.check("QS3 the busy attempt sent again, now idle, is still refused (a new attempt is needed)",
                  again?["decision"] as? String == "refused" && again?["reason"] as? String == "busy:task" && !HostQuit.shared.accepted)

        // A new attempt when idle; then the reply is "lost" and the same
        // attempt arrives on a new connection.
        let accepted = await quit("s2", 1001, instance)
        log.check("QS4 a new attempt when idle is accepted: reason null, the intent `stopped` with the attempt's id, admission closed",
                  accepted?["decision"] as? String == "accepted" && accepted?["reason"] is NSNull && HostQuitIntent.id == "s2"
                  && HostQuitIntent.desired == "stopped" && manager.admissionPaused && HostQuit.shared.accepted)
        let resent = await quit("s2", 1001, instance)
        log.check("QS5 the same attempt on a new connection gets its one decision (accepted), and nothing is written again",
                  resent?["decision"] as? String == "accepted" && HostQuitIntent.counter == 1)
        let ran = await HostContractLab.waitUntilAsync(5) { shutdowns() >= 1 }
        try? await Task.sleep(nanoseconds: 300_000_000)
        log.check("QS6 the graceful shutdown is asked for exactly once", ran && shutdowns() == 1, "\(shutdowns())")
        let older = await quit("s1", 1000, instance)
        let later = await quit("s3", 1002, instance)
        log.check("QS7 an older attempt is superseded; a later one is refused closing",
                  older?["decision"] as? String == "superseded" && older?["reason"] is NSNull
                  && later?["decision"] as? String == "refused" && later?["reason"] as? String == "closing")
        let status = await ask(["type": "host_status"], reply: "host_status_result")
        log.check("QS8 host_status says admission closing and the new intent generation",
                  status?["admission"] as? String == "closing" && status?["intent_counter"] as? Int == 1)

        // No in-place restart, no new work after an accepted quit.
        for command in ["/restart", "/upgrade"] {
            let result = await ask(["type": "command", "line": command], reply: "command_result")
            log.check("QS9 \(command) after an accepted quit is refused in this process",
                      (result?["lines"] as? [String] ?? []).joined().contains("shutting down") && restarts() == 0, "\(String(describing: result))")
        }
        let nack = await ask(["type": "send", "text": "hello"], reply: "nack")
        log.check("QS10 a message after an accepted quit is refused", (nack?["error"] as? String ?? "").contains("shutting down"))
        log.check("QS11 the restart path itself refuses once a quit is accepted", HostQuit.refusesReexec)

        // quit_cancel on the socket.
        reset(manager)
        let cancelled = await ask(["type": "quit_cancel", "attempt": "c1", "seq": 2000], reply: "quit_cancel_result")
        let late = await quit("c1", 2000, instance)
        log.check("QS12 a cancel before its late original: cancelled, then the original is refused cancelled and nothing happens",
                  cancelled?["decision"] as? String == "cancelled" && cancelled?["attempt"] as? String == "c1" && cancelled?["seq"] as? Int == 2000
                  && late?["decision"] as? String == "refused" && late?["reason"] as? String == "cancelled"
                  && !HostQuit.shared.accepted && !manager.admissionPaused)
        let handed = await quit("c2", 2001, instance, intent: "handover")
        let cancelAccepted = await ask(["type": "quit_cancel", "attempt": "c2", "seq": 2001], reply: "quit_cancel_result")
        let oldCancel = await ask(["type": "quit_cancel", "attempt": "c1", "seq": 2000], reply: "quit_cancel_result")
        log.check("QS13 an accepted hand-over writes no intent; its cancel answers accepted; an older cancel is superseded",
                  handed?["decision"] as? String == "accepted" && !FileManager.default.fileExists(atPath: HostFiles.intent.path)
                  && cancelAccepted?["decision"] as? String == "accepted" && oldCancel?["decision"] as? String == "superseded")

        // A hand-over while /restart would be refused.
        reset(manager)
        manager.pauseAdmission()
        let held = await quit("h1", 3000, instance, intent: "handover")
        manager.resumeAdmission()
        log.check("QS14 a hand-over while /restart would be refused is busy:<which>",
                  held?["decision"] as? String == "refused" && (held?["reason"] as? String ?? "").hasPrefix("busy:"), "\(String(describing: held))")
        let stale = await quit("h2", 3001, HostContext.newInstanceID())
        log.check("QS15 another instance's id is stale", stale?["decision"] as? String == "stale" && stale?["reason"] is NSNull)
    }

    /// The intent file as the checks read it.
    enum HostQuitIntent {
        static var id: String? { HostIntent.read().value?.requestID }
        static var desired: String? { HostIntent.read().value?.desired }
        static var counter: Int? { HostIntent.read().value?.counter }
    }

    @MainActor
    private static func afterAcceptance(_ log: HostCheckLog, manager: ConversationManager, instance: String) async {
        // A confirmed stop ends a running task as /stop does, then shuts down.
        reset(manager)
        manager.activeRunId = UUID()
        let confirmed = await quit("k1", 4000, instance, condition: "confirmed")
        log.check("QA1 a confirmed stop is accepted with a task running", confirmed?["decision"] as? String == "accepted" && HostQuitIntent.id == "k1")
        let stopped = await HostContractLab.waitUntilAsync(10) { manager.activeRunId == nil }
        log.check("QA2 the running task is stopped after the reply", stopped)

        // The Stop of the browser menu, on the real manager.
        reset(manager)
        try? HostFiles.ensureDirectory()
        HostContractQuit.seed("stopped", counter: 3, id: "earlier")
        // The page's Stop, as the live menu's action calls it: decided when
        // it is pressed. First a press that cannot be recorded.
        final class Answer: @unchecked Sendable { var out = false }
        let answer = Answer()
        let decide = MenuHost.hostedStopDecision(manager) { [answer] in
            while !answer.out { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        _ = manager.settingsWriter
        HostIntent.failWriteForTesting = true
        HostContractQuit.seed("running", counter: 3, id: "earlier")
        let unrecorded = decide()
        HostIntent.failWriteForTesting = false
        log.check("QA3a a Stop pressed in the menu that cannot be recorded answers no: not closing, admission open, waiting settings writers untouched",
                  unrecorded == .notSaved && !HostQuit.shared.accepted && !manager.admissionPaused && manager.settingsWriterStorage?.gate.admissionClosedReason == nil
                  && HostQuitIntent.desired == "running")
        HostContractQuit.seed("stopped", counter: 3, id: "earlier")
        let pill = decide()
        log.check("QA3 Stop in the menu under a host is decided in the press: the intent first, a new generation over `stopped`, admission closed",
                  pill == .stopping && HostQuitIntent.counter == 4 && (HostQuitIntent.id ?? "").hasPrefix("pill-") && manager.admissionPaused
                  && manager.settingsWriterStorage?.gate.admissionClosedReason != nil)
        let openBefore = HostQuit.shared.deliveriesOpenForTesting
        let secondPress = decide()
        log.check("QA3b a second press while closing still answers yes, writes nothing more, and is owed its page's answer too",
                  secondPress == .stopping && HostQuitIntent.counter == 4 && openBefore == 1 && HostQuit.shared.deliveriesOpenForTesting == 2)
        answer.out = true
        _ = await HostContractLab.waitUntilAsync(3) { HostQuit.shared.deliveriesOpenForTesting == 0 }
        HostExitPlan.writeFinalRecord()
        let record = HostContractLab.json(HostFiles.exit)
        log.check("QA4 its exit record says stop, with the press's id and the intent generation",
                  record?["reason"] as? String == "stop" && record?["request_id"] as? String == HostQuitIntent.id && record?["intent_counter"] as? Int == 4)

        // A failed intent write opens admission again.
        reset(manager)
        HostContractQuit.seed("running", counter: 2, id: "op")
        HostIntent.failWriteForTesting = true
        let failed = await quit("w1", 5000, instance)
        HostIntent.failWriteForTesting = false
        log.check("QA5 a stop whose intent cannot be written: refused intent_write_failed, admission and waiting settings writers untouched, the intent unchanged",
                  failed?["decision"] as? String == "refused" && failed?["reason"] as? String == "intent_write_failed"
                  && !manager.admissionPaused && manager.settingsWriterStorage?.gate.admissionClosedReason == nil
                  && !HostQuit.shared.accepted && HostQuitIntent.counter == 2 && HostQuitIntent.desired == "running")

        // A Briglia without a host honours quit and writes nothing.
        reset(manager)
        let terminal = HostContractLab.terminalState(headless: true)
        HostContext.setForTesting(terminal)
        let plain = await quit("t1", 6000, terminal.instanceID)
        HostExitPlan.writeFinalRecord()
        log.check("QA6 a Briglia without a host accepts a quit and writes neither the intent nor an exit record",
                  plain?["decision"] as? String == "accepted" && manager.admissionPaused
                  && !FileManager.default.fileExists(atPath: HostFiles.intent.path) && !FileManager.default.fileExists(atPath: HostFiles.exit.path))
        // This quit is carried out to its end first: a reset in between
        // would leave its count one short, and QS16 without its shutdown.
        _ = await HostContractLab.waitUntilAsync(5) { HostQuit.shared.deliveriesOpenForTesting == 0 && HostQuit.shared.carryingForTesting == 0 }
        HostContext.setForTesting(HostContractLab.hostedState(nonce: "nonce-socket", instance: instance))
        reset(manager)
    }

    @MainActor
    private static func exitRecords(_ log: HostCheckLog, manager: ConversationManager) {
        reset(manager)
        HostContractQuit.seed("running", counter: 6, id: "op")
        let before = try? Data(contentsOf: HostFiles.intent)
        HostExitPlan.writeFinalRecord()
        let signal = HostContractLab.json(HostFiles.exit)
        log.check("XR1 a shutdown without an accepted quit records `signal` and never touches the intent",
                  signal?["reason"] as? String == "signal" && signal?["nonce"] as? String == "nonce-socket" && signal?["request_id"] == nil
                  && signal?["intent_counter"] as? Int == 6 && (try? Data(contentsOf: HostFiles.intent)) == before)
        for reason in HostExitRecord.Reason.allCases {
            unlink(HostFiles.exit.path)
            let wrote = HostExitRecord.write(reason, detail: reason == .startFailed ? "storage roots" : nil)
            let record = HostContractLab.json(HostFiles.exit)
            log.check("XR2 a hosted Briglia writes the exit record for \(reason.rawValue)",
                      wrote && record?["reason"] as? String == reason.rawValue && record?["nonce"] as? String == "nonce-socket"
                      && record?["instance_id"] as? String == HostContext.instanceID && record?["image"] as? Int == 1
                      && (reason != .startFailed || record?["detail"] as? String == "storage roots"))
        }
        var info = stat()
        log.check("XR3 the exit record is owner-only", stat(HostFiles.exit.path, &info) == 0 && info.st_mode & 0o077 == 0)

        // The restart record: removed by the new image, and only that one.
        HostExitRecord.write(.reexec)
        HostExitRecord.clearReexecAtStart()
        log.check("XR4 the new image removes the restart record of its own launch", !FileManager.default.fileExists(atPath: HostFiles.exit.path))
        HostExitRecord.write(.stop, requestID: "x")
        HostExitRecord.clearReexecAtStart()
        log.check("XR5 any other record is left for the host", HostContractLab.json(HostFiles.exit)?["reason"] as? String == "stop")
        HostExitRecord.write(.reexec)
        HostContext.setForTesting(HostContractLab.hostedState(nonce: "another-launch"))
        HostExitRecord.clearReexecAtStart()
        log.check("XR6 a restart record of another launch is left alone", HostContractLab.json(HostFiles.exit)?["reason"] as? String == "reexec")
        unlink(HostFiles.exit.path)
        HostContext.setForTesting(HostContractLab.terminalState(headless: true))
        log.check("XR7 a Briglia without a host writes no exit record", !HostExitRecord.write(.signal) && !FileManager.default.fileExists(atPath: HostFiles.exit.path))
    }

    /// A `/restart` that is already on its way when a quit is accepted: it
    /// never reaches its exec, and the shutdown is the graceful one.
    @MainActor
    private static func restartInFlight(_ log: HostCheckLog, manager: ConversationManager, instance: String,
                                        shutdowns: () -> Int, restarts: () -> Int) async {
        reset(manager)
        final class Gate { var reached = false; var release: CheckedContinuation<Void, Never>? }
        let gate = Gate()
        ConversationManager.phoneBeforeExecDrainForTesting = {
            gate.reached = true
            await withCheckedContinuation { gate.release = $0 }
        }
        defer { ConversationManager.phoneBeforeExecDrainForTesting = nil }
        let before = shutdowns()
        let parked = HostQuit.parkedForTesting
        Task { @MainActor in await manager.handleTerminalCommand("/restart") { _ in } }
        guard await HostContractLab.waitUntilAsync(10, { gate.reached && gate.release != nil }) else {
            return log.check("QS16 a /restart reaches its last step before the exec", false)
        }
        let accepted = await quit("x1", 9000, instance)
        gate.release?.resume()
        let gaveWay = await HostContractLab.waitUntilAsync(5) { HostQuit.parkedForTesting > parked }
        let asked = await HostContractLab.waitUntilAsync(5) { shutdowns() > before }
        try? await Task.sleep(nanoseconds: 500_000_000)
        log.check("QS16 a quit accepted while a /restart is suspended before its exec: the restart gives way and never execs; the shutdown is asked for once, by the accepted request after its reply",
                  accepted?["decision"] as? String == "accepted" && gaveWay && asked && shutdowns() == before + 1 && restarts() == 0
                  && HostQuitIntent.id == "x1", "\(String(describing: accepted)) gaveWay=\(gaveWay) shutdowns=\(shutdowns() - before) restarts=\(restarts())")
    }

    /// A connection that cannot get its close-on-exec flag is not kept: it
    /// could outlive this image unread.
    @MainActor
    private static func unflagged(_ log: HostCheckLog) async {
        AppChatSocketServer.failCloexecForTesting = true
        let closed: Bool = await Task.detached {
            guard let client = TestChatClient.connect(path: AppChatSocketServer.socketURL.path) else { return true }
            defer { client.closeConnection() }
            var chunk = [UInt8](repeating: 0, count: 4096)
            var pfd = pollfd(fd: client.fd, events: Int16(POLLIN), revents: 0)
            return poll(&pfd, 1, 3000) > 0 && read(client.fd, &chunk, chunk.count) <= 0
        }.value
        AppChatSocketServer.failCloexecForTesting = false
        let answered = await ask(["type": "host_status"], reply: "host_status_result")
        log.check("CX1 a connection whose close-on-exec flag cannot be set is closed at once, and the next one is served",
                  closed && answered != nil)
    }

    /// The page's Stop next to what else can end the process: a hand-over
    /// accepted before it, a restart that gives way, a signal. The stop is
    /// recorded, and the shutdown waits for the page's answer.
    @MainActor
    private static func pageStopOverlaps(_ log: HostCheckLog, manager: ConversationManager, instance: String,
                                         shutdowns: () -> Int, restarts: () -> Int) async {
        // A hand-over accepted on the socket, then Stop in the page.
        reset(manager)
        try? HostFiles.ensureDirectory()
        HostContractQuit.seed("running", counter: 6, id: "op")
        final class Answer: @unchecked Sendable { var out = false }
        var answer = Answer()
        var decide = MenuHost.hostedStopDecision(manager) { [answer] in
            while !answer.out { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        let moved = await quit("m1", 9100, instance, intent: "handover")
        let before = HostQuitIntent.counter
        let pressed = decide()
        HostExitPlan.writeFinalRecord()
        let record = HostContractLab.json(HostFiles.exit)
        log.check("QA6 Stop in the page after a hand-over was accepted on the socket: the page's yes has a recorded stop behind it (intent `stopped`, a new generation, the press's id; the exit record says stop with that id)",
                  moved?["decision"] as? String == "accepted" && before == 6 && pressed == .stopping && HostQuitIntent.desired == "stopped"
                  && HostQuitIntent.counter == 7 && (HostQuitIntent.id ?? "").hasPrefix("pill-")
                  && record?["reason"] as? String == "stop" && record?["request_id"] as? String == HostQuitIntent.id,
                  "\(String(describing: moved)) \(String(describing: record))")
        answer.out = true
        _ = await HostContractLab.waitUntilAsync(3) { HostQuit.shared.deliveriesOpenForTesting == 0 }

        // Stop in the page; then a restart that was on its way gives way,
        // and a signal arrives: nothing starts the shutdown before the page
        // has its answer.
        reset(manager)
        HostContractQuit.seed("running", counter: 6, id: "op")
        final class Gate { var reached = false; var release: CheckedContinuation<Void, Never>? }
        let gate = Gate()
        ConversationManager.phoneBeforeExecDrainForTesting = {
            gate.reached = true
            await withCheckedContinuation { gate.release = $0 }
        }
        defer { ConversationManager.phoneBeforeExecDrainForTesting = nil }
        // (The last two lines of every restart path: the hook, then the
        // exec. The command itself is exercised by QS16; a second one would
        // queue behind that parked restart.)
        Task { @MainActor in
            await manager.settlePhoneLinkBeforeExec()
            UpgradeService.restartNow()
        }
        guard await HostContractLab.waitUntilAsync(10, { gate.reached && gate.release != nil }) else {
            return log.check("QA7 a restart reaches its last step before the exec", false)
        }
        answer = Answer()
        decide = MenuHost.hostedStopDecision(manager) { [answer] in
            while !answer.out { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        let asked = shutdowns()
        let parked = HostQuit.parkedForTesting
        let stop = decide()
        gate.release?.resume()
        let gaveWay = await HostContractLab.waitUntilAsync(5) { HostQuit.parkedForTesting > parked }
        HostQuit.shared.signalJoined()                      // what a SIGTERM does while a quit is accepted
        try? await Task.sleep(nanoseconds: 400_000_000)
        log.check("QA7 Stop in the page, then a restart on its way and a signal: the restart gives way without an exec, and neither starts the shutdown while the page's answer is still on its way",
                  stop == .stopping && gaveWay && restarts() == 0 && shutdowns() == asked && HostQuit.shared.deliveriesOpenForTesting == 1,
                  "gaveWay=\(gaveWay) restarts=\(restarts()) shutdowns=\(shutdowns() - asked)")
        answer.out = true
        let started = await HostContractLab.waitUntilAsync(5) { shutdowns() > asked }
        log.check("QA8 once the page has its answer the shutdown starts", started && restarts() == 0)
        reset(manager)
    }

    /// A confirmed Stop during a task, and a signal while its reply is still
    /// on its way: the order stays reply, task stop (on record), shutdown.
    @MainActor
    private static func signalDuringDelivery(_ log: HostCheckLog, manager: ConversationManager, shutdowns: () -> Int) async {
        reset(manager)
        try? HostFiles.ensureDirectory()
        HostContractQuit.seed("running", counter: 6, id: "op")
        try? StopMarkerStore.replace([])
        manager.stopEntries.removeAll()
        let trigger = Message(role: .user, content: "work on this")
        manager.activeRunId = UUID()
        manager.activeTurnTriggerMessage = trigger
        final class Hold { var reached = false; var go: CheckedContinuation<Void, Never>? }
        let hold = Hold()
        ConversationManager.stopCutoffInterleaveForTesting = {
            hold.reached = true
            await withCheckedContinuation { hold.go = $0 }
        }
        defer { ConversationManager.stopCutoffInterleaveForTesting = nil }
        func onRecord() -> Bool { StopMarkerStore.load().entries.contains { $0.stoppedTurnTriggerId == trigger.id } }
        final class Answer: @unchecked Sendable { var out = false }
        let answer = Answer()
        let decide = MenuHost.hostedStopDecision(manager) { [answer] in
            while !answer.out { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        let asked = shutdowns()
        let pressed = decide()                              // a confirmed Stop, a task running
        HostQuit.shared.signalJoined()                      // SIGTERM while its reply is on its way
        try? await Task.sleep(nanoseconds: 200_000_000)
        let quietDuringDelivery = shutdowns() == asked && !hold.reached
        answer.out = true                                   // the reply is out
        let atStop = await HostContractLab.waitUntilAsync(5) { hold.reached && hold.go != nil }
        try? await Task.sleep(nanoseconds: 200_000_000)
        // The task stop is at its first suspension, its stop not yet on
        // record: this is where a shutdown started by the signal would end
        // the process.
        let quietDuringStop = shutdowns() == asked && !onRecord()
        log.check("QA9 a confirmed Stop during a task, and a signal while its reply is on its way: the signal starts nothing, neither during the delivery nor while the task stop is under way",
                  pressed == .stopping && HostQuit.shared.joinedBySignal && quietDuringDelivery && atStop && quietDuringStop,
                  "delivery=\(quietDuringDelivery) atStop=\(atStop) stop=\(quietDuringStop)")
        var recordedAtShutdown = false
        let counting = HostQuit.shutdownHandler
        HostQuit.shutdownHandler = { recordedAtShutdown = onRecord(); counting?() }
        hold.go?.resume()
        let started = await HostContractLab.waitUntilAsync(8) { shutdowns() > asked }
        HostQuit.shutdownHandler = counting
        log.check("QA10 the shutdown is asked for only after the task stop: the stopped turn is on record on disk by then (what the next start reads), and the task is over",
                  started && recordedAtShutdown && manager.activeRunId == nil && HostQuit.shared.carryingForTesting == 0,
                  "started=\(started) recorded=\(recordedAtShutdown)")
        try? StopMarkerStore.replace([])
        manager.stopEntries.removeAll()
        manager.activeTurnTriggerMessage = nil
        reset(manager)
    }

    /// Settings saves and the teardown: a forwarded save's result is owed
    /// to its caller, and after an accepted quit the production teardown
    /// waits for a writer longer than a signal's shutdown does.
    @MainActor
    private static func savesAndTheTeardown(_ log: HostCheckLog, manager: ConversationManager, instance: String) async {
        reset(manager)
        try? HostFiles.ensureDirectory()
        HostContractQuit.seed("running", counter: 6, id: "op")
        // A save forwarded on the socket while another writer holds the
        // gate: its result is owed from the moment it arrives.
        guard let holder = await manager.settingsWriter.gate.acquire() else { return log.check("QA14 a writer holds the gate", false) }
        final class Saved: @unchecked Sendable { var reply: [String: Any]?; var done = false }
        let saved = Saved()
        let change = PreparedChange(origin: "lab", label: "lab", epoch: 0)
        let object = (try? change.encoded()).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [String: Any]()
        nonisolated(unsafe) let payload = object
        Task.detached {
            let reply = HostContractLab.request(["type": "settings_commit", "change": payload], reply: "settings_result", timeout: 10)
            saved.reply = reply
            saved.done = true
        }
        let owed = await HostContractLab.waitUntilAsync(5) { HostQuit.shared.savesOpenForTesting == 1 }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let held = !saved.done && HostQuit.shared.savesOpenForTesting == 1 && HostQuit.shared.deliveriesOpenForTesting == 0
        manager.settingsWriter.gate.release(holder)
        let finished = await HostContractLab.waitUntilAsync(8) { saved.done }
        let released = await HostContractLab.waitUntilAsync(3) { HostQuit.shared.savesOpenForTesting == 0 }
        log.check("QA14 a settings save forwarded on the socket is owed its result from its arrival (also while it waits behind another writer) until the result is written to its caller, with no limit of its own",
                  owed && held && finished && saved.reply != nil && released,
                  "owed=\(owed) held=\(held) finished=\(finished) released=\(released) reply=\(String(describing: saved.reply))")
        manager.settingsWriterStorage?.gate.reopenAdmission()
        reset(manager)

        // After an accepted quit the production teardown gives a writer the
        // time a writer takes, counted from the acceptance: still waiting
        // past the 8 s of a signal's shutdown.
        HostContractQuit.seed("running", counter: 6, id: "op")
        guard let writer = await manager.settingsWriter.gate.acquire() else { return log.check("QA15 a writer holds the gate", false) }
        final class Teardown: @unchecked Sendable { var started = false; var closed = false }
        let teardown = Teardown()
        let counting = HostQuit.shutdownHandler
        HostQuit.shutdownHandler = {
            guard !teardown.started else { return }
            teardown.started = true
            Task { @MainActor in
                await TerminalSession.settleBeforeClosing(manager)
                teardown.closed = true
            }
        }
        let stop = await quit("w7", 9500, instance, condition: "confirmed")
        let acceptedAt = HostQuit.shared.acceptedAt ?? ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime < acceptedAt + ConversationManager.settingsShutdownLimitSeconds + 0.8 {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let stillWaiting = teardown.started && !teardown.closed && !HostQuit.shared.sealed
        manager.settingsWriter.gate.release(writer)
        let closed = await HostContractLab.waitUntilAsync(3) { teardown.closed }
        let took = ProcessInfo.processInfo.systemUptime - acceptedAt
        log.check("QA15 after an accepted quit the production teardown waits for a settings writer past the 8 s of a signal's shutdown (up to the writer's limit, counted from the acceptance), and goes on as soon as the writer is done",
                  stop?["decision"] as? String == "accepted" && stillWaiting && closed && took < HostQuit.writerLimitSeconds,
                  "\(String(describing: stop)) waiting=\(stillWaiting) closed=\(closed) took=\(took)")
        HostQuit.shutdownHandler = counting
        manager.settingsWriterStorage?.gate.reopenAdmission()
        reset(manager)
    }

    /// The accepted answer asked again on another connection (its first
    /// reply was lost), and the answer to its cancel: each is owed through
    /// its write, and nothing is carried out a second time.
    @MainActor
    private static func answersAskedAgain(_ log: HostCheckLog, manager: ConversationManager, instance: String, shutdowns: () -> Int) async {
        reset(manager)
        try? HostFiles.ensureDirectory()
        HostContractQuit.seed("running", counter: 6, id: "op")
        let stop = await quit("r1", 9600, instance, condition: "confirmed")
        _ = await HostContractLab.waitUntilAsync(5) { HostQuit.shared.deliveriesOpenForTesting == 0 && HostQuit.shared.carryingForTesting == 0 }
        let carried = shutdowns()
        // A connection whose answers do not leave: nobody reads it, and
        // enough is written to it first to fill what the system buffers.
        let path = AppChatSocketServer.socketURL.path
        guard let slow = await Task.detached(operation: { () -> TestChatClient? in
            guard let client = TestChatClient.connect(path: path) else { return nil }
            for index in 0..<400 { client.sendLine(["type": "host_status", "ref": "flood-\(index)"]) }
            return client
        }).value else { return log.check("QA16 the lab connects again", false) }
        nonisolated(unsafe) let unread = slow
        try? await Task.sleep(nanoseconds: 700_000_000)
        unread.sendLine(["type": "quit", "attempt": "r1", "seq": 9600, "instance_id": instance, "intent": "stop", "condition": "confirmed"])
        let replayOwed = await HostContractLab.waitUntilAsync(3) { HostQuit.shared.deliveriesOpenForTesting == 1 }
        let once = HostQuit.shared.carryingForTesting == 0 && shutdowns() == carried
        log.check("QA16 the accepted attempt asked again on another connection: the kept answer is owed through its write, and nothing is carried out a second time (no second task stop, no second shutdown request)",
                  stop?["decision"] as? String == "accepted" && replayOwed && once,
                  "\(String(describing: stop)) owed=\(replayOwed) once=\(once)")
        unread.sendLine(["type": "quit_cancel", "attempt": "r1", "seq": 9600])
        let cancelOwed = await HostContractLab.waitUntilAsync(3) { HostQuit.shared.deliveriesOpenForTesting == 2 }
        final class Flag: @unchecked Sendable { var done = false }
        let seal = Flag()
        Task { @MainActor in await HostQuit.shared.seal(); seal.done = true }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let waited = !seal.done && !HostQuit.shared.sealed
        let bounded = await HostContractLab.waitUntilAsync(HostQuit.socketReplySeconds + 2) { seal.done }
        log.check("QA17 the answer `accepted` to a cancel of the accepted attempt is owed the same way; the teardown waits for both answers, each only up to the socket's limit",
                  cancelOwed && waited && bounded && HostQuit.shared.deliveriesOpenForTesting == 0,
                  "owed=\(cancelOwed) waited=\(waited) bounded=\(bounded)")
        unread.closeConnection()
        manager.settingsWriterStorage?.gate.reopenAdmission()
        reset(manager)
    }

    /// The chat's own exit while an accepted Stop is being carried out, and
    /// a phone's change of the route: the first waits for the task's stop,
    /// the second is owed its result.
    @MainActor
    private static func ownExitAndPhone(_ log: HostCheckLog, manager: ConversationManager, instance: String) async {
        final class Flag: @unchecked Sendable { var done = false }
        // No quit accepted: the chat's exit waits for nothing; a quit that
        // arrives while the chat closes is not admitted.
        reset(manager)
        let plain = Flag()
        Task { @MainActor in await HostQuit.shared.settleBeforeOwnExit(); plain.done = true }
        let atOnce = await HostContractLab.waitUntilAsync(1) { plain.done }
        HostContractQuit.seed("running", counter: 6, id: "op")
        let lateQuit = await Task.detached {
            HostContractLab.request(["type": "quit", "attempt": "c0", "seq": 9690, "instance_id": instance, "intent": "stop", "condition": "confirmed"],
                                    reply: "quit_result", timeout: 2)
        }.value
        log.check("QA18a with no quit accepted the chat's own exit waits for nothing; from then on a quit is not admitted (no decision, no reply, nothing written)",
                  atOnce && HostQuit.shared.sealed && lateQuit == nil && !HostQuit.shared.accepted && HostQuit.shared.latest == nil
                  && HostIntent.read().value?.counter == 6, "\(String(describing: lateQuit))")

        reset(manager)
        try? HostFiles.ensureDirectory()
        HostContractQuit.seed("running", counter: 6, id: "op")
        try? StopMarkerStore.replace([])
        manager.stopEntries.removeAll()
        let trigger = Message(role: .user, content: "work on that")
        manager.activeRunId = UUID()
        manager.activeTurnTriggerMessage = trigger
        final class Hold { var reached = false; var go: CheckedContinuation<Void, Never>? }
        let hold = Hold()
        ConversationManager.stopCutoffInterleaveForTesting = {
            hold.reached = true
            await withCheckedContinuation { hold.go = $0 }
        }
        func onRecord() -> Bool { StopMarkerStore.load().entries.contains { $0.stoppedTurnTriggerId == trigger.id } }
        let stop = await quit("c1", 9700, instance, condition: "confirmed")
        let atStop = await HostContractLab.waitUntilAsync(5) { hold.reached && hold.go != nil }
        // The input ends (or `/quit` is typed) now.
        let exit = Flag()
        var recordedAtExit = false
        Task { @MainActor in
            await HostQuit.shared.settleBeforeOwnExit()
            recordedAtExit = onRecord()
            exit.done = true
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let waits = !exit.done && !onRecord()
        hold.go?.resume()
        ConversationManager.stopCutoffInterleaveForTesting = nil
        let went = await HostContractLab.waitUntilAsync(8) { exit.done }
        log.check("QA18 the chat's own exit (its input ended, /quit) while an accepted Stop is stopping the task: it closes nothing before the task's stop is done, and by then the stopped turn is on record on disk",
                  stop?["decision"] as? String == "accepted" && atStop && waits && went && recordedAtExit,
                  "\(String(describing: stop)) atStop=\(atStop) waits=\(waits) went=\(went) recorded=\(recordedAtExit)")
        try? StopMarkerStore.replace([])
        manager.stopEntries.removeAll()
        manager.activeTurnTriggerMessage = nil
        manager.settingsWriterStorage?.gate.reopenAdmission()
        reset(manager)

        // A phone's change of the route: owed from the request's start
        // until the link has its result.
        guard let secret = try? LinkSecretKey(hex: String(repeating: "07", count: 32)),
              let message = try? ControlMessage(.routeSet, [.init("id", .string("lab-route-1")), .init("effort", .string("high")),
                                                            .init("expect", PhoneRoute.current().json)]) else {
            return log.check("QA19 the lab makes a phone's request", false)
        }
        let context = PhoneRequestContext(device: secret.publicKey, requestID: "lab-route-1", pairingGeneration: 1, wipeGeneration: 0,
                                          validity: PhoneRequestValidity())
        let start = Hold()
        ConversationManager.phoneRequestStartForTesting = { _ in
            start.reached = true
            await withCheckedContinuation { start.go = $0 }
        }
        let answered = Flag()
        Task { @MainActor in
            _ = await manager.runPhoneRequest(message, context: context, deliver: { _ in })
            answered.done = true
        }
        let began = await HostContractLab.waitUntilAsync(5) { start.reached && start.go != nil }
        let owedWhileRunning = HostQuit.shared.savesOpenForTesting == 1
        // (Its authority ends here, so the lab's settings stay as they are.)
        context.validity.revoke()
        start.go?.resume()
        ConversationManager.phoneRequestStartForTesting = nil
        let returned = await HostContractLab.waitUntilAsync(5) { answered.done }
        let released = await HostContractLab.waitUntilAsync(3) { HostQuit.shared.savesOpenForTesting == 0 }
        log.check("QA19 a phone's change of the route is owed its result from the request's start until its result is handed back to the link",
                  began && owedWhileRunning && returned && released, "began=\(began) owed=\(owedWhileRunning) returned=\(returned) released=\(released)")
        reset(manager)
    }

    /// The live page's refusal to take a Telegram bot while Briglia runs:
    /// under the app it names no Terminal command; without the app it is
    /// the text it always was.
    @MainActor
    private static func wordsUnderTheApp(_ log: HostCheckLog) async {
        func refusal(mode: String, lang: String) async -> String {
            var env = MenuEnvironment()
            env.live = MenuLive(mode: mode, stop: {})
            let page = MenuWorkflow(env: env, runner: SetupJobRunner(secrets: [:]))
            _ = await page.handle(["action": "lang", "lang": lang])
            let reply = await page.handle(["action": "telegram_token", "token": "1234567:not-a-token"])
            return reply?["message"] as? String ?? ""
        }
        let appEN = await refusal(mode: "app", lang: "en")
        let appIT = await refusal(mode: "app", lang: "it")
        let plainEN = await refusal(mode: "terminal", lang: "en")
        let plainIT = await refusal(mode: "terminal", lang: "it")
        log.check("QA20 the live page's refusal of a Telegram bot under the app says when Telegram is set up (before the app takes over, or while Briglia is off), with no Terminal command and no step of the app (English and Italian)",
                  appEN == "Briglia is running, and meanwhile a Telegram bot can\u{2019}t be connected or changed on this page. To change the bot, send /switchbot to Briglia on Telegram. Telegram is set up before the Briglia app takes over, or while Briglia is off."
                  && appIT == "Briglia è in funzione, e intanto da questa pagina non si può collegare né cambiare un bot Telegram. Per cambiare bot, invia /switchbot a Briglia su Telegram. Telegram si configura prima che l\u{2019}app Briglia ne prenda il controllo, oppure mentre Briglia non è in funzione.",
                  "\(appEN) | \(appIT)")
        log.check("QA21 without the app the same refusal is the text it always was, byte for byte",
                  plainEN == "Briglia is using this Telegram bot right now. To connect a different one, press Stop, then open briglia menu again \u{2014} or send /switchbot to Briglia on Telegram."
                  && plainIT == "Briglia sta usando questo bot Telegram. Per collegarne un altro premi Ferma, poi riapri briglia menu, oppure invia /switchbot a Briglia su Telegram.",
                  "\(plainEN) | \(plainIT)")
    }

    /// The production teardown and requests that arrive while it runs: it
    /// is waiting for a settings writer when Stop is pressed in the real
    /// page. The page gets its answer before its server closes; after the
    /// teardown sealed, a quit is not admitted.
    @MainActor
    private static func teardownAndLateStop(_ log: HostCheckLog, manager: ConversationManager, instance: String) async {
        reset(manager)
        try? HostFiles.ensureDirectory()
        HostContractQuit.seed("running", counter: 6, id: "op")
        guard let link = try? await MenuHost.open(manager: manager), let url = URLComponents(string: link), let port = url.port,
              let token = url.queryItems?.first(where: { $0.name == "t" })?.value else {
            return log.check("QA11 the live menu opens in the lab", false)
        }
        let host = "127.0.0.1:\(port)"
        let opened = await Task.detached {
            PageClient.request(port: port, "GET /start?t=\(token) HTTP/1.1\r\nHost: \(host)\r\n\r\n")
        }.value
        var cookie = ""
        if let set = opened?.headers["set-cookie"], let at = set.range(of: "bqs=") {
            cookie = String(set[at.upperBound...].prefix(while: { $0 != ";" }))
        }
        let session = cookie
        // A settings writer holds the gate (a save that is being written).
        guard !cookie.isEmpty, let writer = await manager.settingsWriter.gate.acquire() else {
            await MenuHost.stopShared()
            return log.check("QA11 the page has its session and a writer holds the gate", false, "\(String(describing: opened?.status))")
        }
        // The shutdown, when it is asked for, is the production teardown.
        final class Teardown: @unchecked Sendable { var started = false; var closed = false }
        let teardown = Teardown()
        HostQuit.shutdownHandler = {
            guard !teardown.started else { return }
            teardown.started = true
            Task { @MainActor in
                await TerminalSession.settleBeforeClosing(manager)
                teardown.closed = true
            }
        }
        // A hand-over is accepted on the socket and answered; the teardown
        // starts and waits for the writer.
        let moved = await quit("m7", 9300, instance, intent: "handover")
        let waiting = await HostContractLab.waitUntilAsync(5) { teardown.started && manager.settingsWriterStorage?.gate.admissionClosedReason != nil }
        try? await Task.sleep(nanoseconds: 200_000_000)
        let heldByWriter = waiting && !teardown.closed && !HostQuit.shared.sealed
        // Stop in the page, over HTTP as the browser sends it.
        final class Press: @unchecked Sendable { var reply: PageClient.Reply?; var closedWhenAnswered = true; var done = false }
        let press = Press()
        final class PageHold { var reached = false; var go: CheckedContinuation<Void, Never>? }
        let pageHold = PageHold()
        MenuWorkflow.afterPerformForTesting = { action in
            guard action == "finish", !pageHold.reached else { return }
            pageHold.reached = true
            await withCheckedContinuation { pageHold.go = $0 }
        }
        defer { MenuWorkflow.afterPerformForTesting = nil }
        let body = "{\"action\":\"finish\",\"what\":\"stop\"}"
        Task.detached {
            let reply = PageClient.request(port: port, "POST /api/menu HTTP/1.1\r\nHost: \(host)\r\nOrigin: http://\(host)\r\nContent-Type: application/json\r\nX-Briglia-Quick-Setup: 1\r\nCookie: bqs=\(session)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
            press.closedWhenAnswered = teardown.closed
            press.reply = reply
            press.done = true
        }
        // The press is decided (recorded over the hand-over) and its answer
        // is held on its way out. Only now the writer lets go: nothing but
        // the owed answer keeps the teardown from closing the page's server.
        let decided = await HostContractLab.waitUntilAsync(5) {
            HostQuit.shared.acceptedStop && HostQuit.shared.deliveriesOpenForTesting >= 1 && pageHold.reached && pageHold.go != nil
        }
        manager.settingsWriter.gate.release(writer)
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        let waitedForAnswer = !teardown.closed && !HostQuit.shared.sealed && !press.done
        let pageActionOwed = HostQuit.shared.savesOpenForTesting >= 1
        let began = ProcessInfo.processInfo.systemUptime
        pageHold.go?.resume()
        MenuWorkflow.afterPerformForTesting = nil
        let closed = await HostContractLab.waitUntilAsync(12) { teardown.closed && press.done }
        let took = ProcessInfo.processInfo.systemUptime - began
        let answer = (press.reply?.body).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        log.check("QA11 the production teardown, waiting for a settings writer after an accepted hand-over, and then Stop in the page: the stop is recorded, and with the writer done the teardown still closes nothing while the page's answer is on its way",
                  moved?["decision"] as? String == "accepted" && heldByWriter && decided && waitedForAnswer
                  && HostQuitIntent.desired == "stopped" && (HostQuitIntent.id ?? "").hasPrefix("pill-"),
                  "moved=\(String(describing: moved)) held=\(heldByWriter) decided=\(decided) waited=\(waitedForAnswer)")
        log.check("QA12 the page gets its answer (200, ok, closing) while its server is still up; the teardown closes the server only after the page said goodbye (well inside the limit of a reply that never leaves), and is sealed",
                  closed && press.reply?.status == 200 && answer?["ok"] as? Bool == true
                  && (answer?["status"] as? [String: Any])?["closing"] as? String == "stop" && !press.closedWhenAnswered
                  && MenuHost.stopAnswerOut && took < HostQuit.deliveryLimitSeconds - 1 && HostQuit.shared.sealed && HostQuit.shared.deliveriesOpenForTesting == 0,
                  "closed=\(closed) status=\(String(describing: press.reply?.status)) ok=\(String(describing: answer?["ok"])) closedWhenAnswered=\(press.closedWhenAnswered) out=\(MenuHost.stopAnswerOut) took=\(took)")
        let pageActionOut = await HostContractLab.waitUntilAsync(3) { HostQuit.shared.savesOpenForTesting == 0 }
        log.check("QA12b the page's action is owed its answer from the request's arrival until the answer is written: registered while it is on its way, gone once it is out",
                  pageActionOwed && pageActionOut, "owed=\(pageActionOwed) out=\(pageActionOut)")
        // Sealed: a quit on the socket is not admitted. No decision, no
        // reply; the kept attempt is still the hand-over's.
        let late = await Task.detached {
            HostContractLab.request(["type": "quit", "attempt": "late", "seq": 9400, "instance_id": instance, "intent": "stop", "condition": "confirmed"],
                                    reply: "quit_result", timeout: 1.5)
        }.value
        log.check("QA13 once the teardown is sealed a quit is not admitted any more: no reply and nothing decided",
                  late == nil && HostQuit.shared.latest?.attempt == "m7")
        await MenuHost.stopShared()
        manager.settingsWriterStorage?.gate.reopenAdmission()
        reset(manager)
    }

    private static func lastPath(_ log: HostCheckLog) {
        unlink(HostFiles.lastPath.path)
        HostContext.setForTesting(HostContractLab.terminalState(headless: true))
        let wrote = LastPath.recordAtStart(environment: ["PATH": "/opt/tools/bin:relative:/usr/bin:/opt/tools/bin"])
        let record = HostContractLab.json(HostFiles.lastPath)
        var info = stat()
        log.check("LP6 a start without a host records its cleaned tool folders, owner-only",
                  wrote && record?["entries"] as? [String] == ["/opt/tools/bin", "/usr/bin"] && record?["dropped"] as? Int == 2
                  && record?["schema"] as? Int == 1 && record?["at"] is Int
                  && stat(HostFiles.lastPath.path, &info) == 0 && info.st_mode & 0o077 == 0, "\(String(describing: record))")
        unlink(HostFiles.lastPath.path)
        HostContext.setForTesting(HostContractLab.hostedState())
        log.check("LP7 a start under a host never records them",
                  !LastPath.recordAtStart(environment: ["PATH": "/usr/bin"]) && !FileManager.default.fileExists(atPath: HostFiles.lastPath.path))
        HostContext.setForTesting(HostContractLab.terminalState(headless: true))
        log.check("LP8 nor does a start that finds the host's variables in its environment",
                  !LastPath.recordAtStart(environment: ["PATH": "/usr/bin", "BRIGLIA_HOST": "mac-app/1"])
                  && !LastPath.recordAtStart(environment: ["PATH": "/usr/bin", "BRIGLIA_HOST_NONCE": "n"])
                  && !FileManager.default.fileExists(atPath: HostFiles.lastPath.path))
        HostContext.setForTesting(nil)
    }
}


/// A browser's request to the live menu, as bytes on a loopback connection.
enum PageClient {
    struct Reply: Sendable { var status: Int; var headers: [String: String]; var body: Data }

    static func request(port: Int, _ text: String, timeoutSeconds: Double = 8) -> Reply? {
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7F000001).bigEndian)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return nil }
        let bytes = Array(text.utf8)
        var sent = 0
        while sent < bytes.count {
            let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress!.advanced(by: sent), bytes.count - sent) }
            if n <= 0 { return nil }
            sent += n
        }
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        func parsed() -> Reply? {
            guard let split = received.range(of: Data("\r\n\r\n".utf8)),
                  let head = String(data: received[..<split.lowerBound], encoding: .utf8) else { return nil }
            let lines = head.components(separatedBy: "\r\n")
            let status = Int(lines.first?.split(separator: " ").dropFirst().first ?? "0") ?? 0
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
            }
            let body = Data(received[split.upperBound...])
            if let length = headers["content-length"].flatMap({ Int($0) }), body.count < length { return nil }
            return Reply(status: status, headers: headers, body: body)
        }
        while ProcessInfo.processInfo.systemUptime < deadline {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&descriptor, 1, 200) <= 0 { continue }
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            received.append(contentsOf: chunk[0..<n])
            if let reply = parsed(), reply.headers["content-length"] != nil { return reply }
        }
        return parsed()
    }
}
