import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Pure rules: the environment reading, the recorded tool folders, the
/// intent's stop record, the exit record's fields.
enum HostContractUnits {
    static func run(_ log: HostCheckLog) {
        context(log)
        lastPath(log)
        records(log)
        HostContractRound6.units(log)
    }

    private static func context(_ log: HostCheckLog) {
        let id = "0123456789abcdef0123456789abcdef"
        let hosted = HostContext.read(environment: ["BRIGLIA_HOST": "mac-app/1", "BRIGLIA_HOST_NONCE": "n"], pid: 10, headless: true)
        log.check("HU1 a first image makes its own instance id (128 bits, hex) and is image 1",
                  HostContext.isInstanceID(hosted.instanceID) && hosted.image == 1 && hosted.hostValue == "mac-app/1" && hosted.nonce == "n")
        let next = HostContext.read(environment: ["BRIGLIA_INSTANCE_ID": id, "BRIGLIA_IMAGE": "10:2"], pid: 10, headless: true)
        log.check("HU2 the image after an in-place restart keeps the id and is one image on", next.instanceID == id && next.image == 2)
        let other = HostContext.read(environment: ["BRIGLIA_INSTANCE_ID": id, "BRIGLIA_IMAGE": "10:2"], pid: 11, headless: true)
        log.check("HU3 instance values that another process wrote are not believed", other.instanceID != id && other.image == 1)
        for bad in ["10:1", "10:x", "10", ":2", "10:2:3"] {
            let s = HostContext.read(environment: ["BRIGLIA_INSTANCE_ID": id, "BRIGLIA_IMAGE": bad], pid: 10, headless: true)
            log.check("HU4 a malformed image value (\(bad)) starts a new instance", s.instanceID != id && s.image == 1)
        }
        let stripped = HostContext.independentEnvironment(["BRIGLIA_HOST": "h", "BRIGLIA_HOST_NONCE": "n", "BRIGLIA_INSTANCE_ID": id,
                                                           "BRIGLIA_IMAGE": "1:2", "BRIGLIA_HOST_INHERITED": "1", "PATH": "/bin"])
        log.check("HU5 an independent Briglia inherits none of the host and instance variables", stripped == ["PATH": "/bin"])

        HostContext.setForTesting(hosted)
        log.check("HU6 a daemon with the host variable is hosted and says its nonce", HostContext.isHosted && HostContext.nonce == "n" && HostContext.ownerKind == .host)
        HostContext.setForTesting(HostContext.read(environment: ["BRIGLIA_HOST": "mac-app/1", "BRIGLIA_HOST_NONCE": "n"], pid: 10, headless: false))
        log.check("HU7 a chat is never hosted", !HostContext.isHosted && HostContext.ownerKind == .terminalChat && HostContext.nonce == nil)
        HostContext.setForTesting(HostContext.read(environment: ["BRIGLIA_HOST": "mac-app/1", "BRIGLIA_HOST_NONCE": "n", "BRIGLIA_HOST_INHERITED": "1"],
                                                   pid: 10, headless: true))
        log.check("HU8 a daemon started from a hosted daemon's own child is not the host's launch",
                  !HostContext.isHosted && HostContext.ownerKind == .terminalDaemon)
        HostContext.setForTesting(HostContext.read(environment: ["BRIGLIA_SUPERVISED": "1"], pid: 10, headless: true))
        log.check("HU9 a supervised assistant says so", HostContext.ownerKind == .supervised && !HostContext.isHosted)
        HostContext.setForTesting(HostContext.read(environment: [:], pid: 10, headless: true))
        log.check("HU10 a daemon without a host is a terminal daemon", HostContext.ownerKind == .terminalDaemon)
        // The marker across a restart: the host's launch takes it off, a
        // daemon that found it keeps it.
        setenv(HostContext.inheritedKey, "1", 1)
        HostContext.setForTesting(HostContext.read(environment: ["BRIGLIA_HOST": "mac-app/1", "BRIGLIA_HOST_NONCE": "n", "BRIGLIA_HOST_INHERITED": "1"],
                                                   pid: 10, headless: true))
        HostContext.prepareForReexec()
        let kept = ProcessInfo.processInfo.environment[HostContext.inheritedKey] == "1"
        HostContext.setForTesting(hosted)
        HostContext.prepareForReexec()
        let removed = ProcessInfo.processInfo.environment[HostContext.inheritedKey] == nil
        for key in HostContext.allKeys { unsetenv(key) }
        log.check("HU10b a daemon started below a hosted one stays \"not the host's launch\" across its own restart; the host's launch takes the marker off",
                  kept && removed)
        HostContext.setForTesting(nil)
        wording(log)
    }

    /// What a refused start records, and the words under a host.
    private static func wording(_ log: HostCheckLog) {
        var storage = InstanceLease.LeaseError("cannot open")
        storage.storage = true
        let contention = InstanceLease.LeaseError("another instance")
        log.check("HU11 a refused start is `lease_held` only when another process is shown to hold the lease now",
                  TerminalSession.leaseFailureReason(contention, pairingLabel: false, probe: .held) == .leaseHeld
                  && TerminalSession.leaseFailureReason(contention, pairingLabel: true, probe: .held) == .pairingWait)
        log.check("HU12 a lock file that cannot be opened or examined is a failed start, never a holder",
                  TerminalSession.leaseFailureReason(storage, pairingLabel: false, probe: .held) == .startFailed
                  && TerminalSession.leaseFailureReason(contention, pairingLabel: false, probe: .unknown("x")) == .startFailed)
        log.check("HU13 the label a released pairing step left behind is no pairing in progress",
                  TerminalSession.leaseFailureReason(contention, pairingLabel: true, probe: .free) == .startFailed)
        // Without a host the label alone decides the exit, whatever the
        // lock looks like a moment later (the released CLI's rule); under a
        // host the exit code follows the record.
        let probes: [UnleasedInstances.LockProbe] = [.held, .free, .unknown("x")]
        log.check("HU20 without a host, a start that fails on the pairing label always ends 75 with the pairing line; any other label ends 1 with the other instance's message",
                  probes.allSatisfy { probe in
                      let wait = TerminalSession.leaseEnd(contention, pairingLabel: true, probe: probe, hosted: false)
                      let other = TerminalSession.leaseEnd(contention, pairingLabel: false, probe: probe, hosted: false)
                      return wait.code == 75 && wait.line == "· Briglia stays off while the menu connects Telegram; it starts when that step is finished."
                          && other.code == 1 && other.line == "✖ \(contention)"
                  }
                  && TerminalSession.leaseEnd(storage, pairingLabel: true, probe: .held, hosted: false).code == 75)
        log.check("HU21 under a host the exit code and the record agree: 75 only with `pairing_wait`",
                  TerminalSession.leaseEnd(contention, pairingLabel: true, probe: .held, hosted: true) == TerminalSession.LeaseEnd(code: 75, line: TerminalSession.pairingWaitLine, reason: .pairingWait, detail: nil)
                  && TerminalSession.leaseEnd(contention, pairingLabel: true, probe: .free, hosted: true).code == 1
                  && TerminalSession.leaseEnd(contention, pairingLabel: true, probe: .free, hosted: true).reason == .startFailed
                  && TerminalSession.leaseEnd(storage, pairingLabel: true, probe: .held, hosted: true) == TerminalSession.LeaseEnd(code: 1, line: "✖ \(storage)", reason: .startFailed, detail: "instance lock")
                  && TerminalSession.leaseEnd(contention, pairingLabel: false, probe: .held, hosted: true).reason == .leaseHeld)
        log.check("HU14 doctor's setup-mode hint names the Briglia app under a host, in English and Italian, and is what it was without one",
                  Doctor.readinessHint("no provider", running: .setup, hosted: true).contains("open the Briglia app")
                  && Doctor.readinessHint("no provider", running: .starting, hosted: true).contains("apri l\u{2019}app Briglia")
                  && !Doctor.readinessHint("no provider", running: .setup, hosted: true).contains("briglia menu")
                  && Doctor.readinessHint("no provider", running: .setup).contains("run `briglia menu`")
                  && Doctor.readinessHint("no provider", running: .setup, hosted: false) == Doctor.readinessHint("no provider", running: .setup)
                  && Doctor.readinessHint("no provider", running: .full, hosted: true) == Doctor.readinessHint("no provider", running: .full))
        HostContext.setForTesting(HostContractLab.hostedState())
        let hostedMode = MenuHost.runMode(environment: [:])
        HostContext.setForTesting(nil)
        log.check("HU15 the menu's run mode is `app` under a host and what it was without one",
                  hostedMode == "app" && MenuHost.runMode(environment: [:]) == "terminal")
        log.check("HU16 a token is never in a text the pairing child prints, whole or its secret half",
                  TelegramPairSession.scrub("GET https://api.telegram.org/bot123456789:SECRETsecretSECRET/getMe failed; SECRETsecretSECRET", token: "123456789:SECRETsecretSECRET")
                  == "GET https://api.telegram.org/bot•••/getMe failed; •••")
        log.check("HU17 a signal while a quit is accepted joins that quit's shutdown (it is not a second press, and it does not start the shutdown itself); without one it is the ordinary request",
                  TerminalSession.signalAction(quitAccepted: true) == .joinAcceptedQuit && TerminalSession.signalAction(quitAccepted: false) == .request)
        // The page's texts under the Briglia app (read from the page's script).
        let script = QuickSetupPreflight.pageDirectory().flatMap { try? String(contentsOf: $0.appendingPathComponent("menu.js"), encoding: .utf8) } ?? ""
        let underApp = [
            "To start it again, open the Briglia app and turn it on.", "Per riavviarlo, apri l’app Briglia e accendilo.",
            "Close this page any time; open it again from the Briglia app.", "Chiudi questa pagina quando vuoi; riaprila dall’app Briglia.",
            "then open these settings again from the Briglia app.", "poi riapri queste impostazioni dall’app Briglia.",
            "You can close this page; open it again from the Briglia app any time.", "Puoi chiudere questa pagina; riaprila dall’app Briglia quando vuoi.",
            "Open it again from the Briglia app.", "Riaprila dall’app Briglia.",
            "Open the Briglia app to see what happened.", "Apri l’app Briglia per vedere cosa è successo.",
        ]
        let missing = underApp.filter { !script.contains($0) }
        log.check("HU18 the page has its texts for the Briglia app, in English and Italian: the closing screens, the side note, the file-access step, the closed page and the lost connection",
                  !script.isEmpty && missing.isEmpty, "missing: \(missing)")
        log.check("HU19 under the app the Stop in the corner reports to its own notice, shown above every screen; without the app it reports where it did before",
                  script.contains("if (hostedApp()) act('finish', { what: 'stop' }, 'power'); else finish('stop');")
                  && script.contains("var powerNotice = notice('power');")
                  && script.contains("function hostedApp() { return !!S && S.run_mode === 'app'; }"))
        // The two pages that still named the Terminal under the app.
        let used = String(decoding: QuickSetupRouter.usedLinkPage(hostedApp: true).body, as: UTF8.self)
        let usedPlain = String(decoding: QuickSetupRouter.usedLinkPage(hostedApp: false).body, as: UTF8.self)
        HostContext.setForTesting(HostContractLab.hostedState())
        let usedUnderHost = String(decoding: QuickSetupRouter.usedLinkPage.body, as: UTF8.self)
        HostContext.setForTesting(nil)
        let usedWithoutHost = String(decoding: QuickSetupRouter.usedLinkPage.body, as: UTF8.self)
        log.check("HU22 a used menu link under the app sends the user back to the Briglia app, in English and Italian, with no Terminal command; without the app the page is what it was",
                  QuickSetupRouter.usedLinkPage(hostedApp: true).status == 404 && usedUnderHost == used && usedWithoutHost == usedPlain
                  && used.contains("This menu link was already used. Use the Briglia menu tab that is already open, or open the settings again from the Briglia app.")
                  && used.contains("Questo link del menu è già stato usato. Usa la scheda del menu di Briglia già aperta, oppure riapri le impostazioni dall\u{2019}app Briglia.")
                  && !used.contains("briglia menu")
                  && usedPlain.contains("or run <code>briglia menu</code> again.") && usedPlain.contains("oppure esegui di nuovo <code>briglia menu</code>."),
                  used)
        var hostedFinish = ""
        if let from = script.range(of: "function finishView() {"),
           let open = script.range(of: "if (hostedApp()) {", range: from.upperBound..<script.endIndex),
           let close = script.range(of: "\n    }\n", range: open.upperBound..<script.endIndex) {
            hostedFinish = String(script[open.lowerBound..<close.upperBound])
        }
        log.check("HU23 the guided setup's last screen under the app offers Close and the settings: no Start, no Terminal window to keep open (English and Italian)",
                  hostedFinish.contains("Briglia is running, started by the Briglia app. You can close this page.")
                  && hostedFinish.contains("Briglia è in funzione, avviato dall’app Briglia. Puoi chiudere questa pagina.")
                  && hostedFinish.contains("To change anything later, open the settings from the Briglia app.")
                  && hostedFinish.contains("Per cambiare qualcosa in futuro, apri le impostazioni dall’app Briglia.")
                  && hostedFinish.contains("finish('quit')") && hostedFinish.contains("backToDashboard")
                  && !hostedFinish.contains("finish('start')") && !hostedFinish.contains("Terminal") && !hostedFinish.contains("briglia menu"),
                  hostedFinish)
        // Each text is matched as the whole branch it stands in (`? T(` under
        // the app, `: T(` without it): ". Details: send /status to Briglia."
        // alone is also part of the longer security line, so a bare substring
        // would still be found with the short line put back.
        let appOnly = [
            "? T('. Details: send /status to Briglia.', '. Dettagli: invia /status a Briglia.')",
            "? T('🛡️ Security: the local checks found nothing to fix. Details: send /status to Briglia.', '🛡️ Sicurezza: i controlli locali non hanno trovato nulla da sistemare. Dettagli: invia /status a Briglia.')",
            "? T('The OpenAI API was set up outside this page and can’t be changed here. To use something else, add another AI provider and switch to it.', 'L’API di OpenAI è stata configurata fuori da questa pagina e non si può modificare da qui. Per usare altro, aggiungi un altro fornitore AI e passa a quello.')",
        ]
        let kept = [
            ": T('. Details: type briglia doctor in a terminal.', '. Dettagli: scrivi briglia doctor in un terminale.')",
            ": T('🛡️ Security: the local checks found nothing to fix. Details: type briglia doctor in a terminal.', '🛡️ Sicurezza: i controlli locali non hanno trovato nulla da sistemare. Dettagli: scrivi briglia doctor in un terminale.')",
            ": T('The OpenAI API was set up with briglia setup in the terminal: change it there.', 'L’API di OpenAI è stata configurata con briglia setup nel terminale: modificala da lì.')",
        ]
        log.check("HU25 under the app the security line and the OpenAI lane's Edit name Briglia and the page, in English and Italian; the texts without the app are still in the script, unchanged",
                  appOnly.allSatisfy { script.contains($0) } && kept.allSatisfy { script.contains($0) },
                  "missing: \(appOnly.filter { !script.contains($0) } + kept.filter { !script.contains($0) })")
        // The app socket's listener: both flags, or no listener.
        StoragePaths.ensureRoots()
        let scratch = StoragePaths.dataRoot.appendingPathComponent("flags-\(getpid()).sock").path
        AppChatSocketServer.failListenerFlagsForTesting = true
        let refused = AppChatSocketServer.makeListener(path: scratch)
        AppChatSocketServer.failListenerFlagsForTesting = false
        let noName = !FileManager.default.fileExists(atPath: scratch)
        let made = AppChatSocketServer.makeListener(path: scratch)
        var flagsSet = false
        if let made {
            flagsSet = fcntl(made, F_GETFL) & O_NONBLOCK != 0 && fcntl(made, F_GETFD) & FD_CLOEXEC != 0
            close(made)
        }
        unlink(scratch)
        log.check("HU24 the app socket's listener is non-blocking and close-on-exec before it gets its name; when a flag cannot be set there is no listener and no socket file",
                  refused == nil && noName && made != nil && flagsSet)
        // The chat's own exit (its input ended, `/quit`), in the production
        // source: an accepted quit that is being carried out is settled
        // after the input loop and before anything is closed (QA18 is the
        // behaviour of that step; this is where it is called).
        let session = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("TerminalSession.swift")
        let source = (try? String(contentsOf: session, encoding: .utf8)) ?? ""
        var order: [Int] = []
        if let start = source.range(of: "    func runChat(adopting lease: InstanceLease? = nil) async throws {\n"),
           let end = source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex) {
            let body = String(source[start.upperBound..<end.upperBound])
            for step in ["        await inputLoop()\n", "        await HostQuit.shared.settleBeforeOwnExit()\n",
                         "        Self.shutdownChildProcesses(", "        await releaseLease()\n"] {
                order.append(body.components(separatedBy: step).count == 2 ? body.distance(from: body.startIndex, to: body.range(of: step)!.lowerBound) : -1)
            }
        }
        log.check("HU26 the chat's own exit settles an accepted quit right after its input ends, before it ends any child or closes the page, the socket or the lease (in the source of `runChat`)",
                  order.count == 4 && !order.contains(-1) && order == order.sorted(), "\(order) \(session.path)")
    }

    private static func lastPath(_ log: HostCheckLog) {
        let long = "/" + String(repeating: "a", count: 1024)
        let raw = ["/opt/homebrew/bin", "relative/bin", "", ".", "/usr/bin", "/opt/homebrew/bin", long, "/ctl\u{07}bell", "/open", "/sticky", "/usr/bin/"]
            .joined(separator: ":")
        let cleaned = LastPath.clean(raw) { $0 == "/open" }
        log.check("LP1 relative, empty, dot, duplicate, over-long, control-character and open-to-everyone entries are dropped, the first of two kept",
                  cleaned.entries == ["/opt/homebrew/bin", "/usr/bin", "/sticky", "/usr/bin/"] && cleaned.dropped == 7, "\(cleaned)")
        let many = (0..<80).map { "/d\($0)" }.joined(separator: ":")
        let capped = LastPath.clean(many) { _ in false }
        log.check("LP2 at most 64 entries", capped.entries.count == 64 && capped.dropped == 16)
        let fat = (0..<20).map { "/" + String(repeating: Character(UnicodeScalar(UInt8(97 + $0))), count: 1000) }.joined(separator: ":")
        let slim = LastPath.clean(fat) { _ in false }
        log.check("LP3 at most 8 KB in all", slim.entries.map { $0.utf8.count + 1 }.reduce(0, +) <= 8192 && slim.entries.count == 8 && slim.dropped == 12,
                  "\(slim.entries.count) \(slim.dropped)")
        // A real folder anyone can write to, with and without the sticky bit.
        let base = NSTemporaryDirectory() + "lp-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: base + "/wide", withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: base + "/kept", withIntermediateDirectories: true)
        chmod(base + "/wide", 0o777)
        chmod(base + "/kept", 0o1777)
        let real = LastPath.clean("\(base)/wide:\(base)/kept:\(base)/absent")
        log.check("LP4 a folder anyone can write to is dropped unless it has the sticky bit; one that does not exist is kept",
                  real.entries == ["\(base)/kept", "\(base)/absent"] && real.dropped == 1, "\(real)")
        let payload = LastPath.payload(cleaned, now: 5)
        let text = String(decoding: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data(), as: UTF8.self)
        log.check("LP5 the record holds the cleaned list and the number dropped, never a dropped entry's text",
                  payload["schema"] as? Int == 1 && payload["dropped"] as? Int == 7 && !text.contains("relative") && !text.contains("bell")
                  && !text.contains("/open") && !text.contains("aaaa"))
    }

    private static func records(_ log: HostCheckLog) {
        let first = HostIntent.stopRecord(over: nil, requestID: "a", now: 1)
        log.check("IN1 a stop over no file is generation 1, written by the CLI",
                  first?.counter == 1 && first?.desired == "stopped" && first?.writer == "cli" && first?.requestID == "a")
        let running = HostIntent.Record(desired: "running", counter: 7, writer: "starter", requestID: "op", at: 0)
        log.check("IN2 a stop over `running` is the next generation", HostIntent.stopRecord(over: running, requestID: "a", now: 1)?.counter == 8)
        let stopped = HostIntent.Record(desired: "stopped", counter: 8, writer: "cli", requestID: "a", at: 0)
        log.check("IN3 a stop over an existing `stopped` of another request is a new generation",
                  HostIntent.stopRecord(over: stopped, requestID: "b", now: 1)?.counter == 9)
        log.check("IN4 the same request again writes nothing", HostIntent.stopRecord(over: stopped, requestID: "a", now: 1) == nil)
        let sameIdRunning = HostIntent.Record(desired: "running", counter: 9, writer: "starter", requestID: "a", at: 0)
        log.check("IN5 the same id over `running` still writes (only a `stopped` of that id is the write already made)",
                  HostIntent.stopRecord(over: sameIdRunning, requestID: "a", now: 1)?.counter == 10)
        for bad in ["{", "{\"schema\":2,\"desired\":\"stopped\",\"counter\":1,\"writer\":\"cli\",\"at\":1}",
                    "{\"schema\":1,\"desired\":\"paused\",\"counter\":1,\"writer\":\"cli\",\"at\":1}",
                    "{\"schema\":1,\"desired\":\"stopped\",\"counter\":0,\"writer\":\"cli\",\"at\":1}"] {
            if case .notKnown = HostIntent.decode(.value(Data(bad.utf8))) { log.check("IN6 an intent that does not decode is not known", true) }
            else { log.check("IN6 an intent that does not decode is not known", false, bad) }
        }
        for reason in HostExitRecord.Reason.allCases {
            let p = HostExitRecord.payload(reason: reason, requestID: reason == .stop ? "att" : nil, intentCounter: 8,
                                           detail: reason == .startFailed ? "why" : nil, nonce: "n", instanceID: "i", image: 2, now: 9)
            log.check("EX1 the exit record for \(reason.rawValue) carries nonce, instance, image, reason, version and time",
                      p["schema"] as? Int == 1 && p["nonce"] as? String == "n" && p["instance_id"] as? String == "i" && p["image"] as? Int == 2
                      && p["reason"] as? String == reason.rawValue && p["version"] as? String == adaCLIVersion && p["at"] as? Int == 9
                      && p["intent_counter"] as? Int == 8 && (reason != .stop || p["request_id"] as? String == "att")
                      && (reason != .startFailed || p["detail"] as? String == "why"))
        }
        log.check("EX2 the seven reasons", Set(HostExitRecord.Reason.allCases.map(\.rawValue))
                  == ["stop", "handover", "signal", "pairing_wait", "lease_held", "start_failed", "reexec"])
        log.check("TP0 an operation id is letters, digits, '-' and '_', at most 128",
                  TelegramPairSession.validOperation("op-1_A") && !TelegramPairSession.validOperation("") && !TelegramPairSession.validOperation("a b")
                  && !TelegramPairSession.validOperation(String(repeating: "a", count: 129)))
        log.check("KA0 the keep-awake choice is on unless it says false",
                  KeepAwake.choice(fromStored: nil) && KeepAwake.choice(fromStored: "true") && !KeepAwake.choice(fromStored: "false"))
    }
}

/// The latest-attempt rule and the intent file, over a stand-in surface and
/// the real file under the group's roots.
enum HostContractQuit {
    @MainActor
    final class Fake {
        var task = false
        var blocker: String?
        var hosted = true
        var closed = 0
        var writes: [String] = []
        let instance = "11111111111111111111111111111111"
        var surface: HostQuit.Surface {
            HostQuit.Surface(instanceID: instance, hosted: hosted, taskActive: { self.task }, restartBlocker: { self.blocker },
                             closeAdmission: { self.closed += 1 },
                             writeStopIntent: { self.writes.append($0); return HostIntent.writeStop(requestID: $0) })
        }
        func request(_ attempt: String, _ seq: Int64, stop: Bool = true, confirmed: Bool = false, instance other: String? = nil) -> HostQuit.Request {
            HostQuit.Request(attempt: attempt, seq: seq, instanceID: other ?? instance, stop: stop, confirmed: confirmed)
        }
    }

    static func intent() -> HostIntent.Record? { HostIntent.read().value }

    static func seed(_ desired: String, counter: Int, id: String) {
        try? HostFiles.ensureDirectory()
        let record = HostIntent.Record(desired: desired, counter: counter, writer: "starter", requestID: id, at: 1)
        try? PrivateStorage.writeAtomically((try? JSONEncoder().encode(record)) ?? Data(), to: HostFiles.intent, mode: 0o600)
    }

    @MainActor
    static func fresh() -> (HostQuit, Fake) {
        HostQuit.shared.resetForTesting()
        unlink(HostFiles.intent.path)
        return (HostQuit.shared, Fake())
    }

    @MainActor
    static func run(_ log: HostCheckLog) async {
        StoragePaths.ensureRoots()
        HostContext.setForTesting(HostContractLab.hostedState())
        rows(log)
        cancels(log)
        intentFile(log)
        await ownership(log)
        HostQuit.shared.resetForTesting()
        HostContext.setForTesting(nil)
    }

    @MainActor
    private static func rows(_ log: HostCheckLog) {
        var (quit, fake) = fresh()
        seed("running", counter: 7, id: "op")

        // Row 6, then a new attempt when idle (row 7).
        fake.task = true
        let busy = quit.quit(fake.request("a1", 100), on: fake.surface)
        log.check("QR6 a stop \"if idle\" with a task running is refused busy:task, and nothing is written or closed",
                  busy == .refused("busy:task") && intent()?.counter == 7 && intent()?.desired == "running" && fake.closed == 0 && fake.writes.isEmpty && !quit.accepted)
        log.check("QR2 the same attempt again gets its one decision, also once the task has ended (a busy attempt never takes effect)",
                  { fake.task = false; return quit.quit(fake.request("a1", 100), on: fake.surface) }() == .refused("busy:task") && !quit.accepted && intent()?.counter == 7)
        let ok = quit.quit(fake.request("a2", 101), on: fake.surface)
        log.check("QR7 a new attempt when idle is accepted: admission closed, the intent `stopped` with this attempt's id, one generation on",
                  ok == .accepted && quit.accepted && fake.closed == 1 && intent()?.desired == "stopped" && intent()?.counter == 8
                  && intent()?.requestID == "a2" && intent()?.writer == "cli" && HostExitPlan.closing)
        log.check("QR1 an attempt with a lower number is superseded and changes nothing",
                  quit.quit(fake.request("a1", 100), on: fake.surface) == .superseded && intent()?.counter == 8)
        log.check("QR2b the accepted attempt again is accepted again and writes nothing more",
                  quit.quit(fake.request("a2", 101), on: fake.surface) == .accepted && intent()?.counter == 8 && fake.writes == ["a2"] && fake.closed == 1)
        log.check("QR4 a later attempt after an accepted quit is refused closing",
                  quit.quit(fake.request("a3", 102), on: fake.surface) == .refused("closing") && intent()?.counter == 8)

        (quit, fake) = fresh()
        seed("running", counter: 7, id: "op")
        let stale = quit.quit(fake.request("s1", 10, instance: "22222222222222222222222222222222"), on: fake.surface)
        log.check("QR3 another instance's id is stale, kept as that attempt's decision, nothing happens",
                  stale == .stale && quit.quit(fake.request("s1", 10), on: fake.surface) == .stale && !quit.accepted && intent()?.counter == 7)

        // Row 5: a hand-over while /restart would be refused.
        fake.blocker = "archiving"
        log.check("QR5 a hand-over while /restart would be refused is busy:<which>",
                  quit.quit(fake.request("h1", 20, stop: false), on: fake.surface) == .refused("busy:archiving") && !quit.accepted && fake.closed == 0)
        fake.blocker = nil
        let hand = quit.quit(fake.request("h2", 21, stop: false), on: fake.surface)
        log.check("QR7h an accepted hand-over closes admission and never writes the intent",
                  hand == .accepted && fake.closed == 1 && fake.writes.isEmpty && intent()?.counter == 7 && intent()?.desired == "running")

        // A confirmed stop with a task running.
        (quit, fake) = fresh()
        fake.task = true
        log.check("QR7c a confirmed stop is accepted with a task running, over no file: generation 1",
                  quit.quit(fake.request("c1", 5, confirmed: true), on: fake.surface) == .accepted && intent()?.counter == 1 && intent()?.requestID == "c1")

        // A Briglia without a host.
        (quit, fake) = fresh()
        fake.hosted = false
        log.check("QR7n a Briglia without a host accepts and writes no intent",
                  quit.quit(fake.request("n1", 5), on: fake.surface) == .accepted && fake.closed == 1 && fake.writes.isEmpty
                  && { if case .absent = HostIntent.read() { return true } else { return false } }())

        // The Stop of the browser menu.
        (quit, fake) = fresh()
        seed("stopped", counter: 4, id: "old")
        fake.task = true
        let pressed = quit.stopPill(on: fake.surface)
        let firstID = intent()?.requestID ?? ""
        log.check("QP1 Stop in the menu writes the intent first, as a new generation also over `stopped`, with an id of its own",
                  pressed == .recorded && intent()?.counter == 5 && firstID.hasPrefix("pill-") && quit.accepted && fake.closed == 1)
        log.check("QP2 a second press while a stop is accepted is the same outcome and writes nothing more",
                  quit.stopPill(on: fake.surface) == .alreadyStopping && intent()?.counter == 5)
        (quit, fake) = fresh()
        seed("stopped", counter: 5, id: firstID)
        _ = quit.stopPill(on: fake.surface)
        log.check("QP3 each press has a new id (a new generation again)", intent()?.counter == 6 && intent()?.requestID != firstID)

        // A hand-over was accepted first (the intent still says running);
        // then the page's Stop.
        (quit, fake) = fresh()
        seed("running", counter: 7, id: "op")
        let moved = quit.quit(fake.request("h1", 40, stop: false), on: fake.surface)
        let afterMove = intent()
        let overMove = quit.stopPill(on: fake.surface)
        let stopID = intent()?.requestID ?? ""
        HostExitPlan.writeFinalRecord()
        let record = HostContractLab.json(HostFiles.exit)
        log.check("QP4 Stop in the menu after an accepted hand-over records the stop: the intent `stopped` at a new generation with the press's id, and the exit record says stop with that id",
                  moved == .accepted && afterMove?.desired == "running" && afterMove?.counter == 7 && overMove == .recorded
                  && intent()?.desired == "stopped" && intent()?.counter == 8 && stopID.hasPrefix("pill-")
                  && record?["reason"] as? String == "stop" && record?["request_id"] as? String == stopID,
                  "\(String(describing: intent())) \(String(describing: record))")
        unlink(HostFiles.exit.path)
        (quit, fake) = fresh()
        seed("running", counter: 7, id: "op")
        _ = quit.quit(fake.request("h2", 41, stop: false), on: fake.surface)
        HostIntent.failWriteForTesting = true
        let unsaved = quit.stopPill(on: fake.surface)
        HostIntent.failWriteForTesting = false
        HostExitPlan.writeFinalRecord()
        let moveRecord = HostContractLab.json(HostFiles.exit)
        log.check("QP5 the same press when the stop cannot be written is not recorded: the intent as it was, and the exit record still says handover",
                  unsaved == .notRecorded && intent()?.desired == "running" && intent()?.counter == 7
                  && moveRecord?["reason"] as? String == "handover" && moveRecord?["request_id"] as? String == "h2",
                  "\(String(describing: moveRecord))")
        unlink(HostFiles.exit.path)
    }

    /// The teardown closes nothing while a reply is owed, is sealed from
    /// then on, and an accepted quit has one deadline. (The order of an
    /// accepted request itself, with a real manager: the socket group.)
    @MainActor
    private static func ownership(_ log: HostCheckLog) async {
        var (quit, fake) = fresh()
        var asked = 0
        let previous = HostQuit.shutdownHandler
        HostQuit.shutdownHandler = { asked += 1 }
        defer { HostQuit.shutdownHandler = previous }
        var armed = 0
        let previousDeadline = HostQuit.deadlineHandler
        HostQuit.deadlineHandler = { _ in armed += 1 }
        defer { HostQuit.deadlineHandler = previousDeadline }

        final class Flag: @unchecked Sendable { var done = false }
        var sealedFlag = Flag()
        func sealInBackground() -> Flag {
            let flag = Flag()
            Task { @MainActor in await HostQuit.shared.seal(); flag.done = true }
            return flag
        }
        // Without an accepted quit nothing is owed: a signal's teardown
        // passes at once, whatever answers are on their way.
        _ = quit.beginSave()
        sealedFlag = sealInBackground()
        let unowed = await HostContractLab.waitUntilAsync(1) { sealedFlag.done }
        log.check("QO0 without an accepted quit the teardown's seal waits for nothing: a save's answer on its way holds no signal's shutdown up",
                  unowed && quit.sealed && quit.savesOpenForTesting == 1)

        (quit, fake) = fresh()
        seed("running", counter: 7, id: "op")
        _ = quit.quit(fake.request("h3", 78, stop: false), on: fake.surface)
        let first = quit.beginDelivery(limitSeconds: 30)
        let second = quit.beginDelivery(limitSeconds: 30)
        sealedFlag = sealInBackground()
        try? await Task.sleep(nanoseconds: 150_000_000)
        log.check("QO1 after an accepted quit the teardown's seal waits while an answer is still on its way: nothing is closed and nothing is sealed",
                  !sealedFlag.done && !quit.sealed && quit.deliveriesOpenForTesting == 2)
        quit.endDelivery(first)
        try? await Task.sleep(nanoseconds: 150_000_000)
        log.check("QO2 it waits for every answer that is owed", !sealedFlag.done && !quit.sealed)
        quit.endDelivery(second)
        let passed = await HostContractLab.waitUntilAsync(2) { sealedFlag.done }
        log.check("QO3 when the last one is out the teardown goes on, sealed", passed && quit.sealed)
        log.check("QO4 once sealed nothing is registered any more (no answer, no save), and the end of a delivery starts no shutdown by itself",
                  quit.beginDelivery(limitSeconds: 30) == 0 && quit.beginSave() == 0 && quit.deliveriesOpenForTesting == 0
                  && quit.savesOpenForTesting == 0 && asked == 0)

        (quit, fake) = fresh()
        seed("running", counter: 7, id: "op")
        _ = quit.quit(fake.request("h4", 79, stop: false), on: fake.surface)
        _ = quit.beginDelivery(limitSeconds: 0.2)
        sealedFlag = sealInBackground()
        let bounded = await HostContractLab.waitUntilAsync(3) { sealedFlag.done }
        log.check("QO5 an answer to a quit that never gets out holds the teardown only up to its own limit", bounded && quit.deliveriesOpenForTesting == 0)

        // A save's result has no limit of its own: after an accepted quit
        // it is owed until it is out (the quit's one deadline bounds it).
        (quit, fake) = fresh()
        seed("running", counter: 7, id: "op")
        let save = quit.beginSave()
        _ = quit.quit(fake.request("h7", 83, stop: false), on: fake.surface)
        sealedFlag = sealInBackground()
        try? await Task.sleep(nanoseconds: 600_000_000)
        let owedStill = !sealedFlag.done && !quit.sealed && quit.savesOpenForTesting == 1
        quit.endSave(save)
        let afterSave = await HostContractLab.waitUntilAsync(2) { sealedFlag.done }
        log.check("QO5b a save admitted before the quit was accepted is owed its answer: the seal waits for it without a limit of its own, and goes on when it is out",
                  owedStill && afterSave && quit.sealed)

        // Sealed: a Stop in the page is not admitted, and writes nothing.
        (quit, fake) = fresh()
        seed("running", counter: 7, id: "op")
        _ = quit.quit(fake.request("h5", 80, stop: false), on: fake.surface)
        await quit.seal()
        let late = quit.stopPill(on: fake.surface)
        log.check("QO6 a Stop in the page after the teardown sealed (a hand-over is closing the process) is not admitted: nothing is written, the intent and the plan stay",
                  late == .closing && fake.writes.isEmpty && intent()?.desired == "running" && intent()?.counter == 7 && !quit.acceptedStop)
        (quit, fake) = fresh()
        seed("running", counter: 7, id: "op")
        _ = quit.quit(fake.request("s5", 81, confirmed: true), on: fake.surface)
        let early = quit.stopPill(on: fake.surface)
        await quit.seal()
        log.check("QO6b a press over a stop accepted before is told it is stopping while its answer can still be owed; after the seal no press is admitted (none could be owed its answer)",
                  early == .alreadyStopping && quit.stopPill(on: fake.surface) == .closing && fake.writes == ["s5"])

        // A signal while a quit is accepted joins it and starts nothing.
        (quit, fake) = fresh()
        seed("running", counter: 7, id: "op")
        asked = 0
        armed = 0
        log.check("QO7 no quit accepted: no deadline, no writer limit, and the children's cleanup has the budget it always had",
                  quit.acceptedAt == nil && quit.writerDeadline == nil && armed == 0 && HostExitPlan.deadline == nil
                  && HostExitPlan.cleanupBudget(ordinary: 15) == 15 && HostExitPlan.cleanupBudget(ordinary: 3) == 3)
        let before = ProcessInfo.processInfo.systemUptime
        _ = quit.quit(fake.request("h6", 82, stop: false), on: fake.surface)
        quit.signalJoined()
        log.check("QO8 a signal after an accepted quit only joins it: on record, and no shutdown is started by it",
                  quit.joinedBySignal && asked == 0)
        let over = quit.stopPill(on: fake.surface)
        let at = quit.acceptedAt ?? 0
        log.check("QO9 the accepted quit's deadline is armed once, at the first acceptance, and a second acceptance (the page's Stop over a hand-over) does not arm it again or move the writer's limit or the bound on the exit",
                  over == .recorded && armed == 1 && at >= before && at <= ProcessInfo.processInfo.systemUptime
                  && quit.writerDeadline == at + HostQuit.writerLimitSeconds && HostExitPlan.deadline == at + HostQuit.cleanupLimitSeconds)
        // The bound is on the exit: what is left of it is all the cleanup
        // of the children gets, and nothing after it.
        let left = HostExitPlan.cleanupBudget(ordinary: 15)
        let forcedBudget = HostExitPlan.cleanupBudget(ordinary: 3)
        HostExitPlan.reset()
        HostExitPlan.setDeadline(ProcessInfo.processInfo.systemUptime + 1)
        let short = HostExitPlan.cleanupBudget(ordinary: 15)
        HostExitPlan.reset()
        HostExitPlan.setDeadline(ProcessInfo.processInfo.systemUptime - 5)
        let none = HostExitPlan.cleanupBudget(ordinary: 15)
        log.check("QO9b after an accepted quit the cleanup of child processes gets what is left until the cleanup's limit (15 s from the acceptance) and no more (none once it is over): no new wait starts when the settling ends",
                  left > HostQuit.cleanupLimitSeconds - 0.5 && left <= HostQuit.cleanupLimitSeconds && forcedBudget == 3 && short > 0 && short <= 1 && none == 0,
                  "\(left) \(forcedBudget) \(short) \(none)")
        quit.resetForTesting()

        // The numbers: the writer's limit covers the longest thing a
        // settings writer waits for (10 s); the forced end starts after
        // the writer's limit and the save's answer, early enough to be
        // over inside the one bound.
        log.check("QO10 the writer's limit after an accepted quit is longer than the 10 s a writer can wait itself; the forced end starts after the writer's limit plus the save's answer, and every wait of its cleanup ends at 15 s, a second before the 16 s the exit aims at",
                  HostQuit.writerLimitSeconds > 10 + 1 && HostQuit.gracefulLimitSeconds == 16
                  && HostQuit.forceAfterSeconds >= HostQuit.writerLimitSeconds + HostQuit.saveReplySeconds
                  && HostQuit.forceAfterSeconds + HostQuit.forcedCleanupSeconds == HostQuit.cleanupLimitSeconds
                  && HostQuit.forcedCleanupSeconds > 0 && HostQuit.cleanupLimitSeconds + 1 == HostQuit.gracefulLimitSeconds)
        var graceful = 0, forced = 0
        func coordinator(settleMilliseconds: UInt64) -> ShutdownSignalCoordinator {
            graceful = 0; forced = 0
            return ShutdownSignalCoordinator(graceNanoseconds: 100_000_000,
                                             settle: { try? await Task.sleep(nanoseconds: settleMilliseconds * 1_000_000) },
                                             gracefulExit: { graceful += 1 }, forceExit: { forced += 1 })
        }
        var shutdown = coordinator(settleMilliseconds: 400)
        shutdown.armAbsoluteDeadline(due: ProcessInfo.processInfo.systemUptime + 2.0)
        shutdown.requestGraceful()
        _ = await HostContractLab.waitUntilAsync(3) { graceful + forced > 0 }
        log.check("QO11 inside the quit's deadline a settling longer than a signal's grace ends gracefully, not forced", graceful == 1 && forced == 0, "\(graceful) \(forced)")
        shutdown = coordinator(settleMilliseconds: 400)
        shutdown.request()
        shutdown.armAbsoluteDeadline(due: ProcessInfo.processInfo.systemUptime + 2.0)
        shutdown.requestGraceful()
        _ = await HostContractLab.waitUntilAsync(3) { graceful + forced > 0 }
        log.check("QO12 a quit accepted behind a signal replaces the signal's short grace with its own deadline and never forces", graceful == 1 && forced == 0, "\(graceful) \(forced)")
        shutdown = coordinator(settleMilliseconds: 3_000)
        shutdown.armAbsoluteDeadline(due: ProcessInfo.processInfo.systemUptime + 0.3)
        shutdown.requestGraceful()
        try? await Task.sleep(nanoseconds: 100_000_000)
        shutdown.armAbsoluteDeadline(due: ProcessInfo.processInfo.systemUptime + 5.0)      // a later arrival: must move nothing
        shutdown.requestGraceful()
        let start = ProcessInfo.processInfo.systemUptime
        _ = await HostContractLab.waitUntilAsync(2) { graceful + forced > 0 }
        log.check("QO13 the quit's deadline is absolute: armed once, nothing that arrives later moves it, and at its end the shutdown is forced",
                  graceful == 0 && forced == 1 && ProcessInfo.processInfo.systemUptime - start < 1.0, "\(graceful) \(forced)")
        shutdown = coordinator(settleMilliseconds: 400)
        shutdown.request()
        _ = await HostContractLab.waitUntilAsync(3) { graceful + forced > 0 }
        log.check("QO14 without an accepted quit a signal's own grace is what it was (forced after it)", graceful == 0 && forced == 1, "\(graceful) \(forced)")
        // The deadline counts from the acceptance: armed 0.6 s ahead, then
        // the main actor held for a second (as a synchronous read can hold
        // it) before the deadline's task first runs. Forced as soon as the
        // actor is free, not 0.6 s later.
        shutdown = coordinator(settleMilliseconds: 3_000)
        shutdown.armAbsoluteDeadline(due: ProcessInfo.processInfo.systemUptime + 0.6)
        shutdown.requestGraceful()
        usleep(1_000_000)
        let freed = ProcessInfo.processInfo.systemUptime
        _ = await HostContractLab.waitUntilAsync(2) { graceful + forced > 0 }
        let afterFree = ProcessInfo.processInfo.systemUptime - freed
        log.check("QO15 the forced end is due counted from the acceptance, however late its task first runs: with the main actor held past the due time, it comes as soon as the actor is free",
                  graceful == 0 && forced == 1 && afterFree < 0.4, "\(graceful) \(forced) \(afterFree)")
        // (Let the settles of the coordinators above run out.)
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    @MainActor
    private static func cancels(_ log: HostCheckLog) {
        var (quit, fake) = fresh()
        // A cancel that arrives before its (late) original.
        log.check("QC1 a cancel for an attempt that has not arrived closes it as cancelled",
                  quit.cancel(attempt: "x1", seq: 50).decision == "cancelled")
        log.check("QC2 the late original then gets refused cancelled, and nothing happens",
                  quit.quit(fake.request("x1", 50), on: fake.surface) == .refused("cancelled") && !quit.accepted && fake.closed == 0 && fake.writes.isEmpty)
        log.check("QC3 an older cancel is superseded and changes nothing",
                  quit.cancel(attempt: "x0", seq: 49).decision == "superseded" && quit.latest?.seq == 50)
        (quit, fake) = fresh()
        _ = quit.quit(fake.request("y1", 60), on: fake.surface)
        log.check("QC4 a cancel of an accepted attempt answers accepted (it is carried out)",
                  quit.cancel(attempt: "y1", seq: 60).decision == "accepted" && quit.accepted)
        (quit, fake) = fresh()
        fake.task = true
        _ = quit.quit(fake.request("z1", 70), on: fake.surface)
        fake.task = false
        log.check("QC5 a cancel of a refused attempt closes it as cancelled; the attempt can never be accepted afterwards",
                  quit.cancel(attempt: "z1", seq: 70).decision == "cancelled"
                  && quit.quit(fake.request("z1", 70), on: fake.surface) == .refused("cancelled") && !quit.accepted)
        // The in-place restart loses the kept value: the same attempt is decided afresh.
        (quit, fake) = fresh()
        fake.task = true
        _ = quit.quit(fake.request("r1", 80), on: fake.surface)
        quit.resetForTesting()
        fake.task = false
        log.check("QC6 after an in-place restart the same attempt is decided afresh",
                  quit.quit(fake.request("r1", 80), on: fake.surface) == .accepted)
    }

    @MainActor
    private static func intentFile(_ log: HostCheckLog) {
        // A failed write.
        var (quit, fake) = fresh()
        seed("running", counter: 3, id: "op")
        HostIntent.failWriteForTesting = true
        let failed = quit.quit(fake.request("f1", 10), on: fake.surface)
        log.check("IF1 a stop whose intent cannot be written is refused intent_write_failed: admission never touched, not closing, the file as it was",
                  failed == .refused("intent_write_failed") && !quit.accepted && fake.closed == 0 && intent()?.counter == 3
                  && intent()?.desired == "running" && !HostExitPlan.closing)
        (quit, fake) = fresh()
        seed("stopped", counter: 4, id: "other")
        let held = quit.quit(fake.request("f2", 11), on: fake.surface)
        log.check("IF2 the same failure with the file already saying `stopped` is refused too (no new generation, no acceptance): nothing closed, generation 4 as it was",
                  held == .refused("intent_write_failed") && !quit.accepted && fake.closed == 0 && !HostExitPlan.closing
                  && intent()?.counter == 4 && intent()?.requestID == "other")
        HostIntent.failWriteForTesting = false

        // The file is replaced but its folder cannot be flushed.
        (quit, fake) = fresh()
        seed("running", counter: 3, id: "op")
        HostIntent.failFlushForTesting = true
        let unflushed = quit.quit(fake.request("f4", 13), on: fake.surface)
        log.check("IF9 over `running`, a `stopped` that this write's own unconfirmed rename left visible is NOT a durable stop: intent_write_failed, nothing closed",
                  unflushed == .refused("intent_write_failed") && !quit.accepted && fake.closed == 0 && !HostExitPlan.closing)
        // The refused attempt's id is what the file now shows. Asked again
        // while this process lives, the same attempt gets the decision that
        // was kept: the visible id is no acceptance.
        let writesBefore = fake.writes.count
        let askedAgain = quit.quit(fake.request("f4", 13), on: fake.surface)
        log.check("IF9b the same attempt asked again after that refusal answers intent_write_failed again (the kept decision), writes nothing and closes nothing, although the file shows its id",
                  askedAgain == .refused("intent_write_failed") && fake.writes.count == writesBefore && !quit.accepted && fake.closed == 0
                  && intent()?.requestID == "f4", "\(askedAgain) id=\(intent()?.requestID ?? "-")")
        (quit, fake) = fresh()
        seed("stopped", counter: 4, id: "other")
        let overStopped = quit.quit(fake.request("f5", 14), on: fake.surface)
        HostIntent.failFlushForTesting = false
        log.check("IF10 the same failure over a `stopped` that was there before is refused too: intent_write_failed, nothing closed",
                  overStopped == .refused("intent_write_failed") && !quit.accepted && fake.closed == 0 && !HostExitPlan.closing)
        // The same request asking again finds its own generation in the
        // file: accepted without another write, once the folder flushes.
        quit.resetForTesting()
        let again = quit.quit(fake.request("f5", 14), on: fake.surface)
        log.check("IF11 the same request id asking again is accepted without a second write (generation 5 stays)",
                  again == .accepted && quit.accepted && intent()?.counter == 5 && intent()?.requestID == "f5")
        (quit, fake) = fresh()
        seed("stopped", counter: 7, id: "f6")
        HostIntent.failFlushForTesting = true
        let unsure = quit.quit(fake.request("f6", 15), on: fake.surface)
        HostIntent.failFlushForTesting = false
        log.check("IF12 the same request id over its own generation whose folder still cannot be flushed is not accepted",
                  unsure == .refused("intent_write_failed") && !quit.accepted && intent()?.counter == 7)

        // An unreadable intent.
        (quit, fake) = fresh()
        try? HostFiles.ensureDirectory()
        try? PrivateStorage.writeAtomically(Data("{".utf8), to: HostFiles.intent, mode: 0o600)
        log.check("IF3 an intent that cannot be read is never overwritten: intent_write_failed",
                  quit.quit(fake.request("f3", 12), on: fake.surface) == .refused("intent_write_failed")
                  && (try? Data(contentsOf: HostFiles.intent)) == Data("{".utf8))

        // Both orders at the lock, from an existing `stopped` at generation 4.
        // The other writer (a host's compare-and-write of `running`, prepared
        // against generation 4) is played with the file itself.
        (quit, fake) = fresh()
        seed("stopped", counter: 4, id: "old")
        _ = quit.quit(fake.request("o1", 20), on: fake.surface)
        let afterStop = intent()
        log.check("IF4 stop first: the stop is generation 5 over the existing `stopped`, so a write prepared against 4 finds its counter gone",
                  afterStop?.counter == 5 && afterStop?.desired == "stopped" && afterStop?.requestID == "o1" && afterStop?.counter != 4)
        (quit, fake) = fresh()
        seed("stopped", counter: 4, id: "old")
        seed("running", counter: 5, id: "promotion")       // the host's write lands first
        _ = quit.quit(fake.request("o2", 21), on: fake.surface)
        log.check("IF5 host first: the stop then writes generation 6 `stopped`: the stop wins in both orders",
                  intent()?.counter == 6 && intent()?.desired == "stopped" && intent()?.requestID == "o2")

        // The write is one step under the lock: another holder makes it wait.
        (quit, fake) = fresh()
        seed("running", counter: 1, id: "op")
        var sawLockHeld = false
        HostIntent.holdingLockForTesting = {
            if case .busy = ProfileFileLock.take(HostFiles.intentLock) { sawLockHeld = true }
        }
        _ = quit.quit(fake.request("l1", 30), on: fake.surface)
        HostIntent.holdingLockForTesting = nil
        log.check("IF6 the read, the decision and the write happen with the intent lock held", sawLockHeld && intent()?.counter == 2)
        guard case .acquired(let other) = ProfileFileLock.take(HostFiles.intentLock) else { return log.check("IF7 the lock can be taken", false) }
        (quit, fake) = fresh()
        seed("running", counter: 1, id: "op")
        let started = Date()
        let blocked = quit.quit(fake.request("l2", 31), on: fake.surface)
        other.release()
        log.check("IF7 a lock that stays held is a failed write after a bounded wait, never a write without the lock",
                  blocked == .refused("intent_write_failed") && intent()?.counter == 1 && Date().timeIntervalSince(started) < 6)
        // The other writer holds the lock over `stopped` (it compared that
        // generation and is about to write `running`): what the file shows
        // without the lock decides nothing.
        guard case .acquired(let promoter) = ProfileFileLock.take(HostFiles.intentLock) else { return log.check("IF7b the lock can be taken", false) }
        (quit, fake) = fresh()
        seed("stopped", counter: 4, id: "old")
        let overHeldStop = quit.quit(fake.request("l3", 32), on: fake.surface)
        seed("running", counter: 5, id: "promotion")
        promoter.release()
        log.check("IF7b a lock held over `stopped` is never an accepted stop: intent_write_failed, not closing, admission untouched",
                  overHeldStop == .refused("intent_write_failed") && !quit.accepted && fake.closed == 0 && !HostExitPlan.closing
                  && intent()?.desired == "running")
        var info = stat()
        log.check("IF8 the intent, its lock and their folder are owner-only",
                  stat(HostFiles.intent.path, &info) == 0 && info.st_mode & 0o077 == 0
                  && stat(HostFiles.intentLock.path, &info) == 0 && info.st_mode & 0o077 == 0
                  && stat(HostFiles.directory.path, &info) == 0 && info.st_mode & 0o077 == 0)
    }
}
