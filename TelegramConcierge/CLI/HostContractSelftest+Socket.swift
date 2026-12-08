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
        HostQuit.shared.resetForTesting()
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
                  !unrecorded && !HostQuit.shared.accepted && !manager.admissionPaused && manager.settingsWriterStorage?.gate.admissionClosedReason == nil
                  && HostQuitIntent.desired == "running")
        HostContractQuit.seed("stopped", counter: 3, id: "earlier")
        let pill = decide()
        log.check("QA3 Stop in the menu under a host is decided in the press: the intent first, a new generation over `stopped`, admission closed",
                  pill && HostQuitIntent.counter == 4 && (HostQuitIntent.id ?? "").hasPrefix("pill-") && manager.admissionPaused
                  && manager.settingsWriterStorage?.gate.admissionClosedReason != nil)
        log.check("QA3b a second press while closing still answers yes and writes nothing more", decide() && HostQuitIntent.counter == 4)
        answer.out = true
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
                  moved?["decision"] as? String == "accepted" && before == 6 && pressed && HostQuitIntent.desired == "stopped"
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
        HostQuit.shared.askShutdown()                       // what a SIGTERM does while a quit is accepted
        try? await Task.sleep(nanoseconds: 400_000_000)
        log.check("QA7 Stop in the page, then a restart on its way and a signal: the restart gives way without an exec, and neither starts the shutdown while the page's answer is still on its way",
                  stop && gaveWay && restarts() == 0 && shutdowns() == asked && HostQuit.shared.deliveriesOpenForTesting == 1,
                  "gaveWay=\(gaveWay) restarts=\(restarts()) shutdowns=\(shutdowns() - asked)")
        answer.out = true
        let started = await HostContractLab.waitUntilAsync(5) { shutdowns() > asked }
        log.check("QA8 once the page has its answer the shutdown starts", started && restarts() == 0)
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
