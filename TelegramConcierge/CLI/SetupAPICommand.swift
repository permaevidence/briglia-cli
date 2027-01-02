import ArgumentParser
import BrigliaLink
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#endif

// MARK: - `briglia setup-api` — machine-readable setup surface for GUI frontends
//
// Hidden JSON-over-stdio counterpart of the interactive wizard, built for the
// Ubuntu Touch companion app. Contract:
//
//   • argv carries ONLY the verb (status | probe | apply | service). Request
//     documents — and any secrets in them — arrive as one JSON object on
//     stdin: argv is visible in /proc/*/cmdline and `ps` even for an
//     unconfined caller, so a key on argv would leak.
//   • stdout carries exactly one JSON response object; every human-readable
//     progress line from reused wizard/service code goes to stderr.
//   • Every response has {"schema": 1, "ok": Bool}. Failures add
//     "error": {"code", "message"}; probe verdicts use "reason" instead
//     (a failed probe is a result, not an API error). Exit code is 0
//     whenever a response was produced; 64 only for transport-level
//     failures (argv payload, unparseable stdin, unknown verb).
//   • Validation, probing and persistence are the wizard's own code paths
//     (Probes, KeychainHelper, ProviderProfiles), so GUI setup can never
//     drift from `briglia setup`. Where the wizard would exit(1) on a failed
//     save, this returns {"error": {"code": "save_failed"}} instead.
//   • Every apply section is re-applicable at any time — there are no
//     "first run only" semantics (this backs the app's Settings screen).

struct SetupAPI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "setup-api",
        abstract: "Internal: machine-readable setup (JSON on stdin/stdout) for GUI frontends.",
        shouldDisplay: false
    )

    @Argument(help: "status | probe | apply | service | migrate")
    var verb: String

    @Argument(parsing: .remaining, help: .hidden)
    var extra: [String] = []

    func run() async throws {
        AdaCLI.prepareIO()
        // stdout purity: reused wizard/service code prints progress lines
        // (Probes' fallback notice, installUserService, AgentMail install).
        // Redirect fd 1 → stderr for the whole run and write the JSON
        // response to the ORIGINAL stdout at the end, so callers always
        // read exactly one JSON object no matter what the internals print.
        let flushed = fflush(stdout) == 0
        // (0.2.80) Descriptor 2 was closed when this process started: the
        // entry gave it /dev/null (so the saved stdout below can never be
        // descriptor 2). Wait mode has no progress channel then and cancels
        // its attempt.
        if AdaCLI.stderrWasClosedAtStart { SIWCSetupAPI.progressChannelClosedAtStart = true }
        let realStdout = Self.saveOutput(STDOUT_FILENO)
        let redirected = dup2(STDERR_FILENO, STDOUT_FILENO) == STDOUT_FILENO
        let answer = ProtectedAnswer(output: realStdout, gate: SessionExitGate.shared, flush: { fflush(stdout) }) {
            if adaCLIVersion.hasSuffix("-dev"), let ms = Double(ProcessInfo.processInfo.environment["BRIGLIA_TEST_ANSWER_PAUSE_MS"] ?? ""), ms > 0 {
                // Dev-only seam (the barrier opening mid-answer): a line on
                // stderr says the writing interval has begun, then the pause.
                FileHandle.standardError.write(Data("{\"event\":\"test_answer_writing\"}\n".utf8))
                Thread.sleep(forTimeInterval: ms / 1000)
            }
        }
        Self.finish(await dispatch(originalArguments: Array(CommandLine.arguments.dropFirst()),
                                   input: flushed && redirected ? STDIN_FILENO : -1, answer: answer,
                                   registration: { HostDisplayRoster.registration() }))
    }

    static func saveOutput(_ fd: Int32) -> Int32 {
        fcntl(fd, F_DUPFD_CLOEXEC, 3)
    }

    struct ProtectedAnswer {
        let output: Int32
        let gate: SessionExitGate
        let flush: () -> Void
        let pause: () -> Void

        // nil leaves shutdown to the forcing watcher. Keep the last
        // authorization synchronous and inside the writing interval.
        func write(_ payload: [String: Any]?, exitCode: Int32 = 0,
                   refusal: () -> [String: Any]? = { nil }) -> Int32? {
            flush()
            guard gate.beginAnswer() else { return nil }
            pause()
            if let payload, output > STDERR_FILENO {
                SetupAPICore.emit(refusal() ?? payload, toFileDescriptor: output)
            }
            return gate.answerWritten(normal: exitCode)
        }
    }

    private static func finish(_ status: Int32?) -> Never {
        guard let status else { while true { Thread.sleep(forTimeInterval: 60) } }
        Foundation.exit(status)
    }

    func dispatch(originalArguments: [String], input: Int32, answer: ProtectedAnswer,
                  registration: @escaping HostDisplayRoster.Registration) async -> Int32? {
        let realStdout = answer.output
        func respond(_ payload: [String: Any], exitCode: Int32 = 0) -> Never {
            Self.finish(answer.write(payload, exitCode: exitCode))
        }

        if verb == HostDisplayRoster.verb {
            return HostDisplayRoster.live(registration: registration)
                .handle(self, arguments: originalArguments, input: input, answer: answer)
        }
        if verb == "extras-runner" {
            guard extra.isEmpty else { return answer.write(ExtrasAPI.error(.invalid), exitCode: 64) }
            guard fcntl(realStdout, F_SETFD, FD_CLOEXEC) == 0 else { respond(ExtrasAPI.error(.unavailable)) }
            guard let data = try? ExtrasAPI.readInput(.standardInput) else { respond(ExtrasAPI.error(.invalid), exitCode: 64) }
            let reply = ExtrasAPI.handle(data, isDefault: AssistantProfile.isDefault, execute: ExtrasAPI.execute)
            respond(reply.payload, exitCode: reply.exit)
        }
        guard extra.isEmpty else {
            return answer.write(SetupAPICore.transportError(SetupAPICore.argvRefusalMessage), exitCode: 64)
        }
        switch verb {
        case "status":
            respond(await SetupAPICore.status())
        // Host contract: stored facts for a managing program, strictly
        // read-only (HostDiscover); and the Telegram pairing session, a
        // dialogue of JSON lines on stdin and stdout (TelegramPairSession).
        case "discover":
            respond(HostDiscover.reply())
        case "telegram-pair":
            let code = await TelegramPairSession.runOverStandardStreams(output: realStdout)
            fflush(stdout)
            Foundation.exit(code)
        case "migrate":
            // Optional request object ({"rollback": true}); an empty stdin
            // means a forward migration/recovery.
            let data = FileHandle.standardInput.readDataToEndOfFile()
            var request: [String: Any] = [:]
            if !data.isEmpty {
                guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    respond(SetupAPICore.transportError(
                        "stdin must carry one JSON request object (or nothing)"), exitCode: 64)
                }
                request = object
            }
            respond(SetupAPICore.migrate(request))
        case "probe", "apply", "service", "subscription", "telegram-remove":
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard !data.isEmpty,
                  var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                respond(SetupAPICore.transportError(
                    "stdin must carry exactly one JSON request object"), exitCode: 64)
            }
            // (0.2.80) The guarded bot removal, a verb of its own: a binary
            // from before 0.2.80 refuses it before dispatch (unknown verb),
            // so it can never become an unguarded removal of another bot.
            // It is the `apply` removal with its guard, prepared and
            // committed the same way; it takes no request id.
            let telegramGuard: TelegramRemoveGuard?
            if verb == "telegram-remove" {
                do { telegramGuard = try SetupAPICore.telegramRemoveGuard(verbRequest: object) } catch let e as SetupAPICore.APIError {
                    respond(SetupAPICore.errorResponse(code: e.code, message: e.message))
                } catch { respond(SetupAPICore.errorResponse(code: "invalid_value", message: "\(error)")) }
                object = ["telegram": ["remove": true]]
            } else {
                telegramGuard = nil
            }
            // The intake stop across processes (Codex stage-3 S3-R14-1):
            // apply and subscription write state a /deleteuserdata wipe
            // deletes or a Mind import replaces (names, AgentMail key and
            // inbox, the ChatGPT login). Held shared for the whole request;
            // waits (bounded) while the running assistant replaces memory.
            // The migration refusal comes first: a refused request must not
            // touch the roots.
            if verb == "apply" || verb == "subscription" || verb == "telegram-remove" {
                if let refusal = SetupAPICore.migrationRefusal() { respond(refusal) }
                if verb == "apply", object["route_picker"] != nil, !RoutePicker.validEnvelope(object, data: data) {
                    respond(SetupAPICore.errorResponse(code: "invalid_value",
                        message: "route_picker requires a standalone request with request_id and accept_pending set to true."))
                }
                var request = object
                // The caller's own request id (Mac app plan H11): validated
                // and scoped BEFORE anything is dispatched (a sign-in action
                // included), checked against the record before anything is
                // prepared, then carried by the change to the one settings
                // owner, which admits it under its commit token.
                var callerID: String?
                var callerDigest: String?
                if let raw = request.removeValue(forKey: "request_id") {
                    guard let id = raw as? String, SettingsCallerRequests.isValidID(id) else {
                        respond(SetupAPICore.errorResponse(code: "invalid_value",
                            message: "request_id must be 8–64 characters of A–Z, a–z, 0–9, '.', '_' or '-'"))
                    }
                    // Only requests whose preparation changes nothing
                    // durable before the owner admits the id: a sign-in
                    // flow, an install or a pairing would otherwise run
                    // again on a retry.
                    guard verb == "apply",
                          Set(request.keys).subtracting(["accept_pending"]).isSubset(of: SetupAPICore.callerIDSections) else {
                        respond(SetupAPICore.errorResponse(code: "invalid_value",
                            message: "request_id is available only on apply requests with the sections "
                                + SetupAPICore.callerIDSections.sorted().joined(separator: ", ")))
                    }
                    guard let digest = SettingsCallerRequests.digest(of: object) else {
                        respond(SetupAPICore.transportError("the request object could not be serialized"), exitCode: 64)
                    }
                    if let known = await SetupAPICore.knownCallerRequest(id, digest: digest, waitForOutcome: true) { respond(known) }
                    callerID = id
                    callerDigest = digest
                }
                // Sign in with ChatGPT actions (SIWC plan §3.10): forwarded
                // to a running owner, or this process waits as the owner. No
                // replacement lock or lease is held while the human waits.
                // (A request id was refused above: `subscription` takes none.)
                if verb == "subscription", let action = object["action"] as? String, SIWCSetupAPI.actions.contains(action) {
                    guard SIWCSetupAPI.validEnvelope(object, data: data) else {
                        respond(SetupAPICore.errorResponse(code: "invalid_value", message: SIWCRemote.invalidStart))
                    }
                    let answer = await SIWCSetupAPI.perform(object)
                    // (0.2.80) An upgrade barrier decided before wait mode
                    // started anything: no answer; the barrier watcher's
                    // exit (75) ends this process, as at any barrier.
                    if answer[SIWCSetupAPI.barrierEndingKey] != nil { while true { try? await Task.sleep(nanoseconds: 60_000_000_000) } }
                    respond(answer)
                }
                // KEYLESS_WEB_AND_LIVE_MENU plan B.6: the request is prepared
                // here (validation, probes; nothing written) under the shared
                // replacement lock, which is released BEFORE the change is
                // committed by the one settings writer — forwarded to the
                // running Briglia, or under a short instance lease when none
                // runs. A route change while Briglia is busy answers
                // `agent_busy`, or `state: "pending"` with `accept_pending`.
                func tagged(_ reply: [String: Any]) -> [String: Any] {
                    guard let callerID else { return reply }
                    var out = reply
                    out["request_id"] = callerID
                    return out
                }
                let acceptPending = request.removeValue(forKey: "accept_pending") as? Bool == true
                let replacementLock: ProfileFileLock?
                switch MemoryReplacementLock.shared(waitSeconds: MemoryReplacementLock.standaloneWaitSeconds) {
                case .admitted(let lock): replacementLock = lock
                case .busy:
                    respond(tagged(SetupAPICore.errorResponse(code: "memory_operation_in_progress", message: MemoryReplacementLock.busyMessage)))
                case .failed(let why):
                    respond(tagged(SetupAPICore.errorResponse(code: "memory_operation_lock", message: why)))
                }
                let isApply = verb == "apply" || verb == "telegram-remove"
                let (change, prepared) = await SettingsCapture.prepare(origin: "setup-api",
                    label: isApply ? MenuSettings.label(request) : "ChatGPT", acceptPending: acceptPending) {
                    isApply ? await SetupAPICore.apply(request, ownsLease: true, telegramGuard: telegramGuard)
                            : await SubscriptionSetup().perform(request, ownsLease: true)
                }
                replacementLock?.release()
                // A concurrent delivery of this same selector ID can have
                // reached the owner while we were checking the basis or
                // the pending slot. Its record takes precedence on retry.
                if change == nil, request["route_picker"] != nil, let callerID, let callerDigest,
                   let known = await SetupAPICore.knownCallerRequest(callerID, digest: callerDigest, waitForOutcome: false) { respond(known) }
                // A change that does nothing still reaches the owner when it
                // carries a caller id, so the id is recorded and a late
                // retry can never apply it after all.
                guard var change, !change.isNoop || callerID != nil else { respond(tagged(prepared)) }
                if let callerID {
                    change.id = callerID
                    change.requestDigest = callerDigest
                }
                let result = await SettingsClient.commit(change)
                if let callerID {
                    if result.code == SettingsCallerRequests.conflictCode { respond(SetupAPICore.callerConflictReply(callerID)) }
                    // A duplicate the owner detected, or an outcome read
                    // back after a lost reply: rendered from the record,
                    // never from this retry's own preparation.
                    if result.duplicate || result.fromRecord {
                        respond(SetupAPICore.recordedCallerReply(callerID, digest: callerDigest, duplicate: result.duplicate))
                    }
                }
                respond(tagged(SettingsClient.reply(result, prepared: prepared)))
            }
            switch verb {
            case "probe": respond(await SetupAPICore.probe(object))
            default: respond(await SetupAPICore.service(object))
            }
        // Provider operations for a host (Mac app plan H11): the outcome
        // of a change by the caller's request id, read-only; and the cancel
        // of a waiting change by its ticket.
        case "result", "cancel":
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard !data.isEmpty,
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                respond(SetupAPICore.transportError(
                    "stdin must carry exactly one JSON request object"), exitCode: 64)
            }
            if verb == "result" { respond(SetupAPICore.result(object)) }
            if let refusal = SetupAPICore.migrationRefusal() { respond(refusal) }
            respond(await SetupAPICore.cancel(object))
        // Tool packs (toolchain plan §4.4): the Mac app's contract. `ensure`
        // streams progress as JSON lines on stderr; stdout carries the one
        // response object.
        case "packs.status":
            respond(PackStatusText.json(table: PackPinTable.compiled, owner: nil))
        case "packs.ensure", "packs.remove":
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                respond(SetupAPICore.transportError("stdin must carry exactly one JSON request object"), exitCode: 64)
            }
            respond(PackSetupAPI.perform(verb, object))
        // Mac app plan H8: the setup layer wanted, then its packs (no fields;
        // empty stdin or `{}`).
        case "packs.setup":
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard data.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) })
                    || ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?.isEmpty == true else {
                respond(SetupAPICore.transportError("packs.setup takes no fields: send nothing or {}"), exitCode: 64)
            }
            respond(PackSetupAPI.setupLayer())
        default:
            return answer.write(SetupAPICore.transportError(
                "unknown verb '\(verb)' — expected status | probe | apply | service | migrate | packs.status | packs.ensure | packs.remove"), exitCode: 64)
        }
    }
}

// MARK: - Core (selftest-callable, no process I/O of its own)

enum SetupAPICore {
    static let schemaVersion = 2

    static let argvRefusalMessage =
        "unexpected extra arguments — requests (and any secrets in them) must arrive "
        + "as JSON on stdin, never on argv (argv is world-readable via /proc)"

    /// UserDefaults seam: the selftest points this at a throwaway suite so
    /// web-search-backend and legacy-flag reads/writes never touch the
    /// machine's real preferences (the FileDescriptionsStore lesson —
    /// defer-based restore of real keys does not survive a watchdog exit).
    nonisolated(unsafe) static var defaults: UserDefaults = Prefs.store

    struct APIError: Error {
        let code: String
        let message: String
        /// An additive closed word a caller may act on without reading the
        /// message (host picker plan §9.2: `hosts_full`); nil for most.
        var detail: String? = nil
    }

    /// Thrown by an `apply` checkpoint whose authorization was revoked.
    struct CheckpointRevoked: Error {
        let message: String
        init(_ message: String = "this operation was superseded") { self.message = message }
    }

    // MARK: Response plumbing

    private static func base(ok: Bool) -> [String: Any] {
        ["schema": schemaVersion, "ok": ok]
    }

    static func errorResponse(code: String, message: String, detail: String? = nil) -> [String: Any] {
        var payload = base(ok: false)
        var error: [String: Any] = ["code": code, "message": message]
        if let detail { error["detail"] = detail }
        payload["error"] = error
        return payload
    }

    static func transportError(_ message: String) -> [String: Any] {
        errorResponse(code: "transport", message: message)
    }

    private static func saveFailed(_ error: Error) -> APIError {
        APIError(code: "save_failed",
                 message: "could not write \(StoragePaths.configRootDisplay)/secrets.json: "
                 + "\(error.localizedDescription) — fix directory permissions or free disk "
                 + "space; nothing from this section was saved")
    }

    static func emit(_ payload: [String: Any], toFileDescriptor fd: Int32) {
        // Every object on stdout names the answering process's own code
        // (0.2.80, `responder_cdhash`); absent when it cannot be read.
        var payload = payload
        if payload["responder_cdhash"] == nil, let cdhash = ResponderIdentity.cdhash { payload["responder_cdhash"] = cdhash }
        let data = (try? JSONSerialization.data(
            withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? encodeFailedLine()
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try? handle.write(contentsOf: data)
        try? handle.write(contentsOf: Data("\n".utf8))
    }

    /// The literal answer when a reply cannot be encoded; it names the
    /// answering code too (0.2.80).
    static func encodeFailedLine() -> Data {
        let hash = ResponderIdentity.cdhash.map { ",\"responder_cdhash\":\"\($0)\"" } ?? ""
        return Data("""
            {"schema":\(schemaVersion),"ok":false,"error":{"code":"encode_failed",\
            "message":"response was not JSON-encodable"}\(hash)}
            """.utf8)
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    // MARK: status

    static var platformKey: String {
        #if os(Linux)
        #if arch(arm64)
        return "linux-arm64"
        #else
        return "linux-x64"
        #endif
        #else
        return "macos-arm64"
        #endif
    }

    /// Non-destructive probe of the chat/daemon instance lock. There is a
    /// microsecond window where holding the probe lock could make a daemon
    /// starting at that exact instant fail its acquire — it exits and
    /// systemd restarts it 5 s later, acceptable for a status read.
    static func daemonRunning() -> Bool {
        let url = StoragePaths.dataRoot.appendingPathComponent("instance.lock")
        let fd = open(url.path, O_RDWR)
        guard fd >= 0 else { return false }  // never created ⇒ no daemon ever ran
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return true
    }

    static func status() async -> [String: Any] {
        let base = KeychainHelper.loadSnapshot()
        if base[ProviderAccounts.bindingKey] != nil {
            return errorResponse(code: "settings_unreadable", message: ProviderAccounts.unavailable)
        }
        let projected = RoutePicker.projectedStore(base)
        return await SettingsCapture.$current.withValue(SettingsCaptureBox(base: projected)) {
            await projectedStatus(migratingFrom: base)
        }
    }

    private static func projectedStatus(migratingFrom original: [String: String]) async -> [String: Any] {
        var payload = base(ok: true)
        payload["version"] = adaCLIVersion
        // Provider operations for a managing program (Mac app plan H11, F10).
        payload["capabilities"] = capabilities
        payload["result_retention"] = SettingsCallerRequests.maxRecords
        payload["request_id_window"] = SettingsCallerRequests.replayWindow
        payload["settings_pending"] = settingsPendingStatus()
        payload["openrouter_setup_default"] = openRouterSetupDefault()
        payload["subscription_setup"] = ["supported": true, "auth": "device_code", "quota": "unknown",
                                         "siwc_auth": ["browser_callback", "paste_back"]]
        for (key, value) in SIWCSetupAPI.statusFields() { payload[key] = value }
        payload["platform"] = platformKey
        payload["is_ubuntu_touch"] = AgentServiceSupport.isUbuntuTouch()
        payload["wakelock_supported"] = AgentServiceSupport.wakeLockSupported()
        payload["paths"] = ["config": StoragePaths.configRootDisplay,
                            "data": StoragePaths.dataRootDisplay]
        payload["daemon_running"] = daemonRunning()
        payload["migration"] = migrationBlock()
        // Where a running agent serves the companion-app chat protocol.
        // Existence of the socket file ≠ liveness (a crashed process leaves
        // it behind); the app must treat a failed connect as "not running".
        payload["chat_socket"] = [
            "path": AppChatSocketServer.socketURL.path,
            "protocol": AppChatSocketServer.protocolVersion,
        ] as [String: Any]

        var setup: [String: Any] = ["complete": SetupWizard.setupComplete(legacyDefaults: defaults)]
        if let step = KeychainHelper.load(key: SetupWizard.progressKey), !step.isEmpty {
            setup["step_in_progress"] = step
        }
        payload["setup"] = setup

        var profiles: [String: Any] = [:]
        for profile in ProviderProfiles.Profile.allCases {
            if (profile == .openai || profile == .chatgpt) && !ProviderProfiles.isConfigured(profile) { continue }
            var entry: [String: Any] = ["configured": ProviderProfiles.isConfigured(profile)]
            if let model = ProviderProfiles.configuredModel(profile) { entry["model"] = model }
            if let endpoint = ProviderProfiles.configuredEndpoint(profile) { entry["endpoint"] = endpoint }
            if let effort = RoutePicker.profileEffort(profile) { entry["effort"] = effort }
            if let masked = ProviderProfiles.maskedKey(profile) { entry["masked_key"] = masked }
            if let textOnly = ProviderProfiles.textOnly(profile) { entry["text_only"] = textOnly }
            if profile == .openrouter, let host = openRouterHostStatus(KeychainHelper.loadSnapshot()) { entry["host"] = host }
            if ProviderProfiles.wireProtocol(profile) == .responses {
                entry["protocol"] = "responses"
                entry["capabilities"] = ["auth": profile == .chatgpt ? "oauth" : "apiKey", "streaming": true,
                    "encrypted_reasoning_replay": true,
                    "native_tool_media": profile != .chatgpt && (profile != .custom || KeychainHelper.load(key: ProviderProfiles.customNativeMediaKey) != "false")] as [String: Any]
            }
            profiles[profile.rawValue] = entry
        }
        var providers: [String: Any] = ["profiles": profiles]
        if let active = ProviderProfiles.activeProfile() { providers["active"] = active.rawValue }
        // Named servers: the local-server / custom-endpoint profiles above
        // are the carriers of whichever servers are bound to them.
        let serverStore = KeychainHelper.loadSnapshot()
        payload["route_picker"] = await RoutePicker.snapshot(serverStore, migratingFrom: original).json
        if let servers = ProviderServers.list(serverStore) {
            let activeServer = ProviderServers.activeServer(serverStore)?.id
            providers["servers"] = servers.map { server -> [String: Any] in
                var entry: [String: Any] = ["id": server.id, "name": server.name, "endpoint": server.baseURL, "model": server.model,
                                            "text_only": server.textOnly, "keyed": server.keyed, "active": server.id == activeServer]
                if let masked = server.maskedKey { entry["masked_key"] = masked }
                if let effort = server.effort { entry["effort"] = effort }
                if server.responses { entry["protocol"] = "responses" }
                return entry
            }
            if let activeServer { providers["active_server"] = activeServer }
        } else {
            providers["servers_damaged"] = true
        }
        payload["providers"] = providers

        // Catalog served here so no GUI ever hardcodes the model list.
        payload["opencode_catalog"] = OpenCodeGo.choices.map {
            ["id": $0.id, "label": $0.label, "text_only": $0.textOnly] as [String: Any]
        }
        payload["opencode_default_model"] = OpenCodeGo.defaultModel
        // Web research subagent switch (WEB_SUBAGENT_PLAN §4.8): `enabled` is
        // the stored flag, `active` whether it currently applies (subagents
        // on too), `preset_available` whether the Web preset would appear
        // (a search service is available: a Serper key or free search).
        let webSnapshot = KeychainHelper.loadSnapshot()
        let searchService = KeylessSearchSwitch.resolve(snapshot: webSnapshot)
        payload["web_subagent"] = ["enabled": AvailableTools.webSubagentEnabled,
                                   "active": AvailableTools.webSubagentActive,
                                   "preset_available": searchService != .none && AvailableTools.webSubagentActive] as [String: Any]
        // Search service and page reader (KEYLESS_WEB plan A.8; additive).
        // `keyless_search` is the stored choice: true|false|"default".
        let storedKeyless: Any
        switch KeylessSearchSwitch.stored(webSnapshot) {
        case .on: storedKeyless = true
        case .off: storedKeyless = false
        case .unset: storedKeyless = "default"
        }
        payload["web"] = ["search_service": searchService.rawValue,
                          "keyless_search": storedKeyless,
                          "keyless_search_effective": KeylessSearchSwitch.keylessEnabled(webSnapshot),
                          "page_reader": (webSnapshot[KeychainHelper.jinaApiKeyKey] ?? "").isEmpty ? "jina-keyless" : "jina-key"] as [String: Any]
        // The phone app switch (PHONE_MENU_DEFAULT_ON_PLAN §3.6): the saved
        // choice, and the running owner's own answer when it can be asked.
        payload["phone_app"] = SetupAPICore.phoneAppStatus(PhoneOwner.ask())

        func keyStatus(_ storageKey: String) -> [String: Any] {
            guard let value = KeychainHelper.load(key: storageKey), !value.isEmpty else {
                return ["set": false]
            }
            return ["set": true, "masked": WizardIO.masked(value)]
        }
        payload["keys"] = [
            "openai": keyStatus(KeychainHelper.openAITranscriptionApiKeyKey),
            "serper": keyStatus(KeychainHelper.serperApiKeyKey),
            "jina": keyStatus(KeychainHelper.jinaApiKeyKey),
            "agentmail": keyStatus(KeychainHelper.agentMailApiKeyKey),
        ]

        // Voice/images/OCR routing (MediaRouting): "openai" with an OpenAI
        // key, "openrouter" with a saved OpenRouter key and no OpenAI key
        // (any main provider), else absent. `openai_key_optional`: an
        // OpenRouter key serves voice, images and OCR, so an OpenAI key is
        // optional for them (web page reading is not described here).
        let mediaSnapshot = KeychainHelper.loadSnapshot()
        var media: [String: Any] = ["image_backend": MediaRouting.imageBackend(stored: mediaSnapshot).rawValue,
                                    "openai_key_optional": MediaRouting.servesMedia(stored: mediaSnapshot)]
        if let via = MediaRouting.voiceAndImagesVia(stored: mediaSnapshot) { media["via"] = via }
        payload["media"] = media

        var identity: [String: Any] = [
            "user_name": KeychainHelper.load(key: KeychainHelper.userNameKey) ?? "",
            "assistant_name": KeychainHelper.load(key: KeychainHelper.assistantNameKey) ?? "Bree",
        ]
        // `assistant_new`: setup may still ask for the first assistant's name
        // and character. Both fields are left out when they can't be read.
        if let first = MachineDirectory().firstAssistant() {
            identity["assistant_character"] = first.character.rawValue
            identity["assistant_new"] = first.isNew
        }
        payload["identity"] = identity

        var email: [String: Any] = ["provider": EmailCalendarProvider.current.rawValue]
        let inbox = EmailCalendarProvider.agentMailInboxAddress
        if !inbox.isEmpty { email["agentmail_inbox"] = inbox }
        email["agentmail_broker_installed"] = AgentMailService.agentMailBrokerInstalled()
        let foreign = AgentMailService.foreignAgentMailInstalls()
        if !foreign.isEmpty { email["agentmail_foreign_installs"] = foreign }
        payload["email_calendar"] = email

        var telegram: [String: Any] = ["configured": TelegramConfig.isConfigured]
        if let token = KeychainHelper.load(key: KeychainHelper.telegramBotTokenKey), !token.isEmpty {
            telegram["masked_token"] = WizardIO.masked(token)
        }
        if let chatId = KeychainHelper.load(key: KeychainHelper.telegramChatIdKey), !chatId.isEmpty {
            telegram["chat_id"] = chatId
        }
        if let username = KeychainHelper.load(key: KeychainHelper.telegramBotUsernameKey), !username.isEmpty {
            telegram["bot_username"] = username
        }
        payload["telegram"] = telegram

        let storedBackend = webSnapshot[WebSearchBackend.secretsSelectionKey]
            ?? (ProviderAccounts.enabled ? nil : defaults.string(forKey: WebSearchBackend.selectionKey))
        let resolvedBackend = WebSearchBackend.resolve(
            override: nil,
            stored: storedBackend,
            hasOpenAIKey: WebSearchBackend.usesOpenAI(webSnapshot),
            hasLegacyOpenRouterKey: !(webSnapshot[KeychainHelper.openRouterApiKeyKey] ?? "").isEmpty)
        // `active` keeps its meaning for existing clients (the stored or
        // inferred choice, one of the selectable backends). `serving` is what
        // answers now: "chatgpt" while the main provider is the ChatGPT
        // subscription (derived, never stored).
        let serving: WebSearchBackend = WebSearchBackend.subscriptionFollowActive ? .chatgpt : resolvedBackend
        payload["web_search"] = [
            "active": resolvedBackend.rawValue,
            "serving": serving.rawValue,
            "follows_subscription": serving == .chatgpt,
            "explicit": WebSearchBackend.parseSelectable(storedBackend) != nil,
        ] as [String: Any]
        payload["text_only_mode"] = KeychainHelper.load(key: KeychainHelper.textOnlyModelEnabledKey) == "true"
        payload["toolchain"] = [
            "tools": UserdataToolchain.status().map {
                ["name": $0.name, "package": $0.package,
                 "present": $0.present, "source": $0.source,
                 "optional": $0.optional] as [String: Any]
            },
            // capability marker for the app: this CLI accepts
            // {toolchain: {upgrade: true}}
            "upgrade_supported": true,
        ] as [String: Any]

        #if os(Linux)
        payload["service"] = serviceStatusBlock()
        #else
        payload["service"] = ["supported": false]
        #endif
        if includeDesktopEvidence {
            for (key, value) in QuickSetupEvidence.statusAdditions() { payload[key] = value }
        }
        return payload
    }

    /// Desktop quick-setup additions (§6.2) run the toolchain doctor and
    /// statvfs; the UT app's status calls do not need them.
    nonisolated(unsafe) static var includeDesktopEvidence = !AgentServiceSupport.isUbuntuTouch()

    // MARK: probe

    /// The address and key of a keyed probe (H11 item 4): the address
    /// normalized as `server.save` does; the key typed in the request, or
    /// the saved key of `server_id` only when the address equals that
    /// server's saved address (`server.save`'s own comparison); then the key
    /// rule, before anything is sent.
    static func keyedTarget(_ request: [String: Any], defaultBase: String?) throws -> (base: String, key: String?) {
        guard let raw = nonEmptyString(request["base_url"]) ?? defaultBase else {
            throw APIError(code: "missing_field", message: "this probe needs 'base_url'")
        }
        guard let base = ProviderServers.normalizeBase(raw) else {
            throw APIError(code: "invalid_value", message: "That address doesn’t look right. It looks like http://localhost:1234/v1.")
        }
        var key = nonEmptyString(request["api_key"])
        if key == nil, let serverID = nonEmptyString(request["server_id"]) {
            guard let servers = ProviderServers.list(KeychainHelper.loadSnapshot()) else {
                throw APIError(code: "settings_unreadable", message: "The saved servers can't be read.")
            }
            guard let server = servers.first(where: { $0.id == serverID }) else {
                throw APIError(code: "not_found", message: "No saved server has this id.")
            }
            if server.apiKey != nil, server.baseURL != base {
                throw APIError(code: "stored_key_other_address",
                               message: "The saved key belongs to another address, so it was not sent. Type the key for this address.")
            }
            key = server.apiKey
        }
        if key != nil, !ProviderServers.keySafe(base) {
            throw APIError(code: "insecure_address", message: KeyedHTTP.addressRefusalMessage)
        }
        return (base, key)
    }

    /// A keyed probe's failure, typed when the key rule refused it, and
    /// never carrying the key back (a server can echo it in an error body).
    /// The refusals are recognized by the prefix the rule's own text starts
    /// with; text a server chose never starts a failure.
    static func keyedVerdict(_ failure: String?, key: String?) -> [String: Any] {
        if let failure, failure.hasPrefix(KeyedHTTP.redirectRefusalPrefix) {
            return errorResponse(code: "insecure_redirect", message: KeyedHTTP.redirectRefusalMessage)
        }
        if let failure, failure.hasPrefix(KeyedHTTP.addressRefusalPrefix) {
            return errorResponse(code: "insecure_address", message: KeyedHTTP.addressRefusalMessage)
        }
        var payload = base(ok: failure == nil)
        if let failure { payload["reason"] = Probes.redacting(key, in: failure) }
        return payload
    }

    /// A Responses probe's verdict. It is never followed through a redirect
    /// (its transport refuses every one, as before): an answer whose STATUS
    /// is 3xx is `insecure_redirect`, the key sent nowhere else.
    static func responsesVerdict(_ failure: Probes.ResponsesProbeFailure?, key: String) -> [String: Any] {
        switch failure {
        case nil: return keyedVerdict(nil, key: key)
        case .redirect?:
            return errorResponse(code: "insecure_redirect",
                message: "The server answered with a redirect. A Responses server is not followed through redirects, so the key was sent nowhere else; use the address it redirects to.")
        case .refused(let text)?, .failed(let text)?: return keyedVerdict(text, key: key)
        }
    }

    /// A server's model list, without any name that carries the key the
    /// request was sent with (a server can echo it; the phone's rule).
    static func modelsReply(_ result: Result<[String], MenuLocalModelsError>, key: String?) -> [String: Any] {
        switch result {
        case .success(let models):
            var payload = base(ok: true)
            // Any name that contains the key, however short the key (the
            // phone's own listing rule, `PhoneKeys.scrubbed`).
            payload["models"] = models.filter { PhoneKeys.scrubbed($0, key) != nil }
            return payload
        case .failure(let why):
            switch why {
            case .badAddress: return errorResponse(code: "invalid_value", message: "That address doesn’t look right.")
            case .unreachable: return errorResponse(code: "unreachable", message: "Nothing answered at this address.")
            case .http(let status):
                var r = errorResponse(code: "http_error", message: "The server answered with HTTP \(status).")
                r["status"] = status
                return r
            case .noModels: return errorResponse(code: "no_models", message: "The server answered and lists no model.")
            case .insecureAddress: return errorResponse(code: "insecure_address", message: KeyedHTTP.addressRefusalMessage)
            case .insecureRedirect: return errorResponse(code: "insecure_redirect", message: KeyedHTTP.redirectRefusalMessage)
            }
        }
    }

    static func probe(_ request: [String: Any]) async -> [String: Any] {
        guard let kind = nonEmptyString(request["kind"]) else {
            return errorResponse(code: "missing_field", message: "probe needs a 'kind'")
        }
        func require(_ field: String) throws -> String {
            guard let value = nonEmptyString(request[field]) else {
                throw APIError(code: "missing_field", message: "probe kind '\(kind)' needs '\(field)'")
            }
            return value
        }
        func verdict(_ failure: String?) -> [String: Any] {
            var payload = base(ok: failure == nil)
            if let failure { payload["reason"] = failure }
            return payload
        }
        do {
            switch kind {
            case "opencode":
                let key = try require("api_key")
                return verdict(await Probes.chatCompletion(
                    baseURL: OpenCodeGo.baseURL, apiKey: key,
                    model: OpenCodeGo.defaultModel, fallbackModels: OpenCodeGo.probeFallbacks))
            case "openrouter":
                let key = try require("api_key")
                let model = nonEmptyString(request["model"]) ?? ProviderProfiles.openRouterSetupDefaultModel
                return verdict(await Probes.chatCompletion(
                    baseURL: "https://openrouter.ai/api/v1", apiKey: key, model: model))
            case "custom":
                let target = try keyedTarget(request, defaultBase: nil)
                let model = try require("model")
                guard let key = target.key else { throw APIError(code: "missing_field", message: "probe kind 'custom' needs 'api_key' (or a 'server_id' whose saved key is for this address)") }
                return keyedVerdict(await Probes.chatCompletion(baseURL: target.base, apiKey: key, model: model), key: key)
            case "responses":
                let target = try keyedTarget(request, defaultBase: "https://api.openai.com/v1")
                let model = try require("model")
                guard let key = target.key else { throw APIError(code: "missing_field", message: "probe kind 'responses' needs 'api_key' (or a 'server_id' whose saved key is for this address)") }
                return responsesVerdict(await Probes.responsesProbe(baseURL: target.base, apiKey: key, model: model), key: key)
            case "models":
                // A server's model list (H11 item 4), with its key when it
                // needs one: the key rule first, names only.
                let target = try keyedTarget(request, defaultBase: nil)
                return modelsReply(await MenuEnvironment.listLocalModels(baseURL: target.base, apiKey: target.key), key: target.key)
            case "route_hosts":
                return base(ok: true).merging(try await RoutePicker.hostsReply(try require("model"))) { $1 }
            case "local":
                // Normalized as `server.save` does (no key is sent).
                guard let base = ProviderServers.normalizeBase(try require("base_url")) else {
                    throw APIError(code: "invalid_value", message: "That address doesn’t look right. It looks like http://localhost:1234/v1.")
                }
                let model = try require("model")
                return verdict(await Probes.chatCompletion(baseURL: base, apiKey: nil, model: model))
            case "openai":
                return verdict(await Probes.openAI(apiKey: try require("api_key")))
            case "serper":
                return verdict(await Probes.serper(apiKey: try require("api_key")))
            case "jina":
                return verdict(await Probes.jina(apiKey: try require("api_key")))
            case "telegram":
                let token = try require("token")
                let failure = await Probes.telegram(token: token)
                var payload = verdict(failure)
                // Best-effort enrichment so the GUI can show which bot the
                // token belongs to; the verdict itself is the shared probe's.
                if failure == nil, let username = await telegramBotUsername(token: token) {
                    payload["bot_username"] = username
                }
                return payload
            case "telegram_chat":
                // Coupled token + chat-ID verification (quick setup's one
                // Telegram row): getMe, then getChat — private chats only.
                let token = try require("token")
                let chatId = try require("chat_id")
                let result = await telegramChatProbe(token: token, chatId: chatId)
                var payload = verdict(result.failure)
                if let code = result.reasonCode { payload["reason_code"] = code }
                if let u = result.botUsername { payload["bot_username"] = u }
                if let t = result.chatTitle { payload["chat_title"] = t }
                if let u = result.chatUsername { payload["chat_username"] = u }
                return payload
            case "agentmail":
                let key = try require("api_key")
                // `reason_code` (additive): the kind of failure as data, so a
                // caller can tell a refused key from an unreachable service.
                let (failure, code, inboxes) = await AgentMailService.probeKeyClassified(key)
                var payload = verdict(failure)
                if let code { payload["reason_code"] = code }
                if failure == nil { payload["inboxes"] = inboxes }
                return payload
            default:
                return errorResponse(code: "unknown_kind", message: "unknown probe kind '\(kind)'")
            }
        } catch let error as APIError {
            return errorResponse(code: error.code, message: error.message)
        } catch {
            return errorResponse(code: "internal", message: error.localizedDescription)
        }
    }

    struct TelegramChatProbe {
        var failure: String?
        var reasonCode: String?
        var botUsername: String?
        var chatTitle: String?
        var chatUsername: String?
    }

    /// Selftest seam: replaces the network calls.
    nonisolated(unsafe) static var telegramChatProbeOverride: ((String, String) async -> TelegramChatProbe)?

    /// A failure never repeats the token (Telegram's or the transport's
    /// text can carry it back).
    static func telegramChatProbe(token: String, chatId: String) async -> TelegramChatProbe {
        var out = await telegramChatProbeUnredacted(token: token, chatId: chatId)
        out.failure = out.failure.map { Probes.redacting(token, in: $0) }
        return out
    }

    private static func telegramChatProbeUnredacted(token: String, chatId: String) async -> TelegramChatProbe {
        if let telegramChatProbeOverride { return await telegramChatProbeOverride(token, chatId) }
        var out = TelegramChatProbe()
        switch TelegramPairing.parseChatId(chatId) {
        case .failure(.notNumeric):
            out.failure = "chat ID must be numeric (letters mean it's a username — use @userinfobot to get the numeric ID)"
            out.reasonCode = "not_numeric"
            return out
        case .failure(.notPrivate):
            out.failure = TelegramPairing.privateChatExplanation
            out.reasonCode = "not_private"
            return out
        case .success: break
        }
        if let failure = await Probes.telegram(token: token) {
            out.failure = failure
            out.reasonCode = "bad_token"
            return out
        }
        out.botUsername = await telegramBotUsername(token: token)
        guard let url = URL(string: DevProbeOverride.url("https://api.telegram.org/bot\(token)/getChat?chat_id=\(chatId)", dev: "/telegram/bot\(token)/getChat?chat_id=\(chatId)")) else {
            out.failure = "invalid token format"; return out
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code != 200 || json?["ok"] as? Bool != true {
                let description = (json?["description"] as? String) ?? "HTTP \(code)"
                if description.lowercased().contains("chat not found") {
                    out.failure = "chat not found — open @\(out.botUsername ?? "yourbot") in Telegram, send /start, then tap Retry"
                    out.reasonCode = "chat_not_found"
                } else {
                    out.failure = "Telegram getChat failed: \(description)"
                    out.reasonCode = "getchat_failed"
                }
                return out
            }
            let result = json?["result"] as? [String: Any] ?? [:]
            guard result["type"] as? String == "private" else {
                out.failure = TelegramPairing.privateChatExplanation
                out.reasonCode = "not_private"
                return out
            }
            let first = result["first_name"] as? String ?? ""
            let last = result["last_name"] as? String ?? ""
            out.chatTitle = [first, last].filter { !$0.isEmpty }.joined(separator: " ")
            out.chatUsername = result["username"] as? String
        } catch {
            out.failure = "Telegram unreachable: \(error.localizedDescription)"
            out.reasonCode = "unreachable"
        }
        return out
    }

    private static func telegramBotUsername(token: String) async -> String? {
        guard let url = URL(string: DevProbeOverride.url("https://api.telegram.org/bot\(token)/getMe", dev: "/telegram/bot\(token)/getMe")) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let result = json["result"] as? [String: Any] else { return nil }
        return result["username"] as? String
    }

    // MARK: apply

    /// Sections process in a fixed order; each commits independently (its own
    /// atomic batch), so a failure aborts the REMAINING sections and reports
    /// what already committed via "applied".
    /// `checkpoint` (plan §6.5): called by the sections that await between
    /// writes — after the AgentMail probe, immediately before its
    /// `saveBatch`, and before the CLI install — so a caller whose
    /// authorization was revoked mid-section aborts with nothing further
    /// written. A throw surfaces as `superseded` with `applied` listing what
    /// committed before it. `setup-api` and the UT app pass nothing.
    ///
    /// `pairingReceipt`: only the Telegram pairing session passes it (host
    /// contract): its operation id, saved in the same batch as the bot and
    /// the chat. Nothing in the request itself can set it.
    static func apply(_ request: [String: Any], ownsLease: Bool = false, checkpoint generationCheckpoint: () throws -> Void = {},
                      pairingReceipt: String? = nil, telegramGuard: TelegramRemoveGuard? = nil) async -> [String: Any] {
        if let refusal = migrationRefusal() { return refusal }
        if Task.isCancelled && !OpenRouterPinMap.broken(32) {
            var payload = errorResponse(code: "cancelled", message: "cancelled before anything was saved")
            payload["applied"] = [String]()
            return payload
        }
        // (0.2.80) The bot removal's guards belong to `setup-api
        // telegram-remove` (an older binary refuses that verb). In `apply`,
        // at either level, they are refused before any section is touched.
        if telegramGuard == nil, request["expect_masked_token"] != nil || request["keep_a_way"] != nil
            || (request["telegram"] as? [String: Any]).map({ $0["expect_masked_token"] != nil || $0["keep_a_way"] != nil }) == true {
            var payload = errorResponse(code: "invalid_value", message: "expect_masked_token and keep_a_way go with setup-api telegram-remove, not apply")
            payload["applied"] = [String]()
            return payload
        }
        // The picker validates the exact saved snapshot before any edit.
        if request["route_picker"] == nil { ProviderProfiles.ensureMigrated() }
        var applied: [String] = []
        var warnings: [String] = []
        var pinWritten: Bool?
        var pinRecovered = false
        var hostPin: OpenRouterProviderPin.PinOutcome?
        // Cancellation is its own condition (separate from the caller's
        // generation checkpoint): checked on entry and before every write.
        func checkpoint() throws {
            if !OpenRouterPinMap.broken(32) { try Task.checkCancellation() }
            try generationCheckpoint()
        }
        do {
            try checkpoint()
            if request["route_picker"] != nil {
                hostPin = try await RoutePicker.apply(request)
                try checkpoint()
                applied.append("route_picker")
            }
            if let section = request["provider"] as? [String: Any] {
                // OpenRouter: the new model's host list is read HERE, before
                // any write and outside the store lock (or taken from the
                // caller, the menu, which reads it before its barrier). The
                // basis is captured BEFORE that await and enforced in the
                // save transaction (§13.2).
                let (listing, listingBasis) = try await openRouterListing(for: section)
                try checkpoint()
                hostPin = try applyProvider(section, ownsLease: ownsLease, checkpoint: checkpoint, listing: listing, listingBasis: listingBasis)
                applied.append("provider")
            }
            if hostPin != nil {
                switch hostPin {
                case .presetSkipped(let model, let reason)?:
                    warnings.append("openrouter host: \(OpenRouterPresets.preset(forModel: model)?.autoHostName ?? "the preset host") couldn't be selected (\(reason)); no pin written, OpenRouter chooses the host")
                case .unreadable?:
                    warnings.append("openrouter host: saved per-model hosts are unreadable; routing automatic until a host is chosen")
                case .keptUnverified(let pins, let reason)?:
                    warnings.append("openrouter host: pin \(pins.joined(separator: ",")) kept but not verified for the new model (\(reason)); requests fail if that host doesn't serve it — /orprovider off releases it")
                case .released(let pins, _)?:
                    warnings.append("openrouter host: pin \(pins.joined(separator: ",")) released — that host doesn't serve the new model")
                default: break
                }
            }
            if let section = request["openrouter_pin"] as? [String: Any] {
                try checkpoint()
                let (wrote, recovered) = try applyOpenRouterPin(section)
                pinWritten = wrote
                pinRecovered = recovered
                applied.append("openrouter_pin")
                if !wrote { warnings.append("openrouter_pin: unchanged (already the saved choice)") }
            }
            if let section = request["server"] as? [String: Any] {
                try applyServer(section, ownsLease: ownsLease, checkpoint: checkpoint)
                applied.append("server")
            }
            if let section = request["openai"] as? [String: Any] {
                try applyOpenAI(section)
                applied.append("openai")
            }
            if let section = request["serper"] as? [String: Any] {
                try applySimpleKey(section, storageKey: KeychainHelper.serperApiKeyKey, sectionName: "serper")
                applied.append("serper")
            }
            if let section = request["jina"] as? [String: Any] {
                try applySimpleKey(section, storageKey: KeychainHelper.jinaApiKeyKey, sectionName: "jina")
                applied.append("jina")
            }
            if let section = request["identity"] as? [String: Any] {
                try applyIdentity(section)
                applied.append("identity")
            }
            if let section = request["assistant"] as? [String: Any] {
                try applyAssistantName(section)
                applied.append("assistant")
            }
            if let section = request["telegram"] as? [String: Any] {
                try applyTelegram(section, pairingReceipt: pairingReceipt, guardValue: telegramGuard)
                applied.append("telegram")
            }
            if let section = request["email_calendar"] as? [String: Any] {
                try await applyEmailCalendar(section, warnings: &warnings, checkpoint: checkpoint)
                applied.append("email_calendar")
            }
            if let section = request["web"] as? [String: Any] {
                // Only `keyless_search` (true|false|"default"); other web
                // fields are status-only.
                guard let value = section["keyless_search"] else {
                    throw APIError(code: "invalid_value", message: "web section supports {keyless_search: true|false|\"default\"}")
                }
                if let flag = value as? Bool {
                    try KeychainHelper.save(key: KeychainHelper.keylessSearchKey, value: flag ? "true" : "false")
                } else if let text = value as? String, text == "default" {
                    try KeychainHelper.delete(key: KeychainHelper.keylessSearchKey)
                } else {
                    throw APIError(code: "invalid_value", message: "web.keyless_search must be true, false or \"default\"")
                }
                applied.append("web")
            }
            if let section = request["phone_app"] as? [String: Any] {
                // Only `enabled` (true|false|"default"), like web.keyless_search.
                guard let value = section["enabled"] else {
                    throw APIError(code: "invalid_value", message: "phone_app section supports {enabled: true|false|\"default\"}")
                }
                if let flag = value as? Bool {
                    try KeychainHelper.save(key: KeychainHelper.phoneAppEnabledKey, value: flag ? "true" : "false")
                } else if let text = value as? String, text == "default" {
                    try KeychainHelper.delete(key: KeychainHelper.phoneAppEnabledKey)
                } else {
                    throw APIError(code: "invalid_value", message: "phone_app.enabled must be true, false or \"default\"")
                }
                applied.append("phone_app")
            }
            if let section = request["keep_awake"] as? [String: Any] {
                // Only `enabled` (true|false|"default"); on when absent.
                guard let value = section["enabled"] else {
                    throw APIError(code: "invalid_value", message: "keep_awake section supports {enabled: true|false|\"default\"}")
                }
                // A JSON true or false only: a number (0, 1) is not one.
                if BashTools.isJSONBoolean(value), let flag = value as? Bool {
                    try KeychainHelper.save(key: KeychainHelper.keepAwakeEnabledKey, value: flag ? "true" : "false")
                } else if let text = value as? String, text == "default" {
                    try KeychainHelper.delete(key: KeychainHelper.keepAwakeEnabledKey)
                } else {
                    throw APIError(code: "invalid_value", message: "keep_awake.enabled must be true, false or \"default\"")
                }
                applied.append("keep_awake")
            }
            if let backend = request["web_search_backend"] {
                guard let raw = nonEmptyString(backend),
                      let parsed = WebSearchBackend.parseSelectable(raw) else {
                    throw APIError(code: "invalid_value",
                                   message: "web_search_backend must be openrouter|openai|opencode")
                }
                try saveWebBackend(parsed.rawValue)
                applied.append("web_search_backend")
            }
            if let section = request["toolchain"] as? [String: Any] {
                let wantsInstall = section["install"] as? Bool == true
                let wantsUpgrade = section["upgrade"] as? Bool == true
                guard wantsInstall != wantsUpgrade else {
                    throw APIError(code: "invalid_value",
                                   message: "toolchain section supports {install: true, pandoc: bool, libreoffice: bool} OR {upgrade: true}")
                }
                // Long-running (apt on phone networks) — progress to stderr,
                // stdout stays reserved for the single JSON response.
                func stderrProgress(_ line: String) {
                    FileHandle.standardError.write(Data(("toolchain: \(line)\n").utf8))
                }
                let report: UserdataToolchain.InstallReport
                if wantsUpgrade {
                    report = await Task.detached(priority: .userInitiated) {
                        UserdataToolchain.upgradeSync(progress: stderrProgress)
                    }.value
                } else {
                    let pandoc = section["pandoc"] as? Bool == true
                    let libreoffice = section["libreoffice"] as? Bool == true
                    report = await Task.detached(priority: .userInitiated) {
                        UserdataToolchain.installSync(includePandoc: pandoc,
                                                      includeLibreOffice: libreoffice,
                                                      progress: stderrProgress)
                    }.value
                }
                guard report.ok else {
                    throw APIError(code: wantsUpgrade ? "toolchain_upgrade_failed"
                                                      : "toolchain_install_failed",
                                   message: report.failures.joined(separator: "; "))
                }
                if !report.wrappers.isEmpty {
                    warnings.append((wantsUpgrade ? "toolchain rebuilt on userdata: "
                                                  : "toolchain installed to userdata: ")
                                    + report.wrappers.joined(separator: ", "))
                }
                if wantsUpgrade {
                    // the outcome lives in the notes ("everything up to
                    // date…" / "upgraded: …") — surface them to the app
                    warnings.append(contentsOf: report.notes.filter {
                        !$0.contains("cleaned up")
                    })
                }
                applied.append("toolchain")
            }
            if request["mark_complete"] as? Bool == true {
                do {
                    try KeychainHelper.delete(key: SetupWizard.progressKey)
                    try KeychainHelper.save(key: SetupWizard.completeKey, value: "true")
                } catch { throw saveFailed(error) }
                applied.append("mark_complete")
            }
            guard !applied.isEmpty else {
                throw APIError(code: "empty_request",
                               message: "no recognized sections — expected any of: provider, server, openai, "
                               + "serper, jina, identity, assistant, telegram, email_calendar, "
                               + "web_search_backend, toolchain, mark_complete, openrouter_pin")
            }
        } catch let error as APIError {
            var payload = errorResponse(code: error.code, message: error.message, detail: error.detail)
            payload["applied"] = applied  // sections committed before the failure
            return payload
        } catch let error as CheckpointRevoked {
            var payload = errorResponse(code: "superseded", message: error.message)
            payload["applied"] = applied
            return payload
        } catch is CancellationError {
            var payload = errorResponse(code: "cancelled", message: "cancelled before anything further was saved")
            payload["applied"] = applied
            return payload
        } catch {
            var payload = errorResponse(code: "internal", message: error.localizedDescription)
            payload["applied"] = applied
            return payload
        }
        var payload = base(ok: true)
        payload["applied"] = applied
        if let pinWritten { payload["openrouter_pin_written"] = pinWritten }
        // (Host picker plan §8.6) Only when the saved hosts were unreadable
        // and were backed up and recreated: ordinary replies are unchanged.
        if pinRecovered { payload["openrouter_pin_recovered"] = true }
        if let hostPin { payload["openrouter_host_pin"] = hostPin.json }
        if !warnings.isEmpty { payload["warnings"] = warnings }
        let running = daemonRunning()
        payload["daemon_running"] = running
        payload["restart_needed"] = running
        return payload
    }

    /// The host list an OpenRouter provider save needs (nil = none), read
    /// before any write. `host_listing` supplied by the caller wins:
    /// `{"model","hosts"}` / `{"model","error"}` / `{"skip": true}` (the
    /// caller decided none is needed and nothing is fetched here).
    /// `default_host_pin: true` asks for the new-setup default host.
    /// Returns the listing and the routing basis it was obtained against:
    /// captured here before the await when setup-api looks it up, or the
    /// caller's `listing_basis` for a supplied listing (nil = unknown, which
    /// the save treats as stale unless `expected_basis` pins everything).
    static func openRouterListing(for section: [String: Any]) async throws -> (OpenRouterProviderPin.HostListing?, OpenRouterPinMap.RoutingBasis?) {
        let presetPin = try presetHostPinFlag(section)
        guard nonEmptyString(section["profile"])?.lowercased() == ProviderProfiles.Profile.openrouter.rawValue,
              section["remove"] as? Bool != true, let model = nonEmptyString(section["model"]) else {
            if section["host_listing"] != nil || section["default_host_pin"] != nil || section["preset_host_pin"] != nil
                || section["expected_basis"] != nil || section["listing_basis"] != nil {
                guard nonEmptyString(section["profile"])?.lowercased() == ProviderProfiles.Profile.openrouter.rawValue else {
                    throw APIError(code: "invalid_value", message: "host_listing/preset_host_pin/expected_basis/listing_basis apply to the openrouter profile only")
                }
            }
            return (nil, nil)
        }
        guard OpenRouterPinMap.isValidModelID(model) else {
            throw APIError(code: "invalid_value", message: "provider.model is not a valid OpenRouter model id")
        }
        let suppliedBasis = try routingBasis(section["listing_basis"], field: "listing_basis")
        if let raw = section["host_listing"] {
            guard let object = raw as? [String: Any] else {
                throw APIError(code: "invalid_value", message: "provider.host_listing must be an object")
            }
            if object["skip"] as? Bool == true, object.count == 1 { return (nil, suppliedBasis) }
            guard let listing = OpenRouterProviderPin.HostListing(json: object) else {
                throw APIError(code: "invalid_value", message: "provider.host_listing must be {model, endpoints}, {model, hosts} or {model, error}")
            }
            return (listing, suppliedBasis)
        }
        let store = KeychainHelper.loadSnapshot()
        let basis = OpenRouterPinMap.broken(29) ? nil : OpenRouterPinMap.RoutingBasis.of(store)
        let key = nonEmptyString(section["api_key"]) ?? nonEmptyString(store[KeychainHelper.openRouterApiKeyKey])
        // Cancellation propagates: the whole apply aborts before any write.
        let listing = try await OpenRouterProviderPin.listingIfNeeded(store: store, newModel: model, apiKey: key, presetHostPin: presetPin)
        return (listing, basis)
    }

    /// `preset_host_pin` (new) and `default_host_pin` (legacy alias): JSON
    /// booleans when present, absent = false, a conflict is refused.
    static func presetHostPinFlag(_ section: [String: Any]) throws -> Bool {
        var values: [Bool] = []
        for name in ["preset_host_pin", "default_host_pin"] {
            guard let raw = section[name] else { continue }
            guard BashTools.isJSONBoolean(raw), let value = raw as? Bool else {
                throw APIError(code: "invalid_value", message: "provider.\(name) must be a boolean")
            }
            values.append(value)
        }
        if values.count == 2, values[0] != values[1] {
            throw APIError(code: "invalid_value", message: "provider.preset_host_pin and default_host_pin disagree")
        }
        return values.first ?? false
    }

    /// The caller's expected routing basis (the menu), compared inside the
    /// locked write. `{active_profile, llm_provider, model, map, legacy}`.
    /// `settings` (optional, profile saves only) is the menu's
    /// `OpenRouterProviderPin.settingsDigest`: effort and both vision slots.
    static func expectedBasis(_ raw: Any?) throws -> OpenRouterPinMap.RoutingBasis? {
        try routingBasis(raw, field: "expected_basis", allowSettings: true)
    }

    static func expectedSettings(_ raw: Any?) throws -> String? {
        guard let obj = raw as? [String: Any], let value = obj["settings"] else { return nil }
        guard let text = value as? String, !text.isEmpty else {
            throw APIError(code: "invalid_value", message: "expected_basis.settings must be a non-empty string")
        }
        return text
    }

    static func routingBasis(_ raw: Any?, field: String, allowSettings: Bool = false) throws -> OpenRouterPinMap.RoutingBasis? {
        guard let raw else { return nil }
        let allowed: Set<String> = allowSettings ? ["active_profile", "llm_provider", "model", "map", "legacy", "settings"]
                                                 : ["active_profile", "llm_provider", "model", "map", "legacy"]
        guard let obj = raw as? [String: Any], let map = obj["map"] as? String, Set(obj.keys).isSubset(of: allowed) else {
            throw APIError(code: "invalid_value", message: "\(field) must be {active_profile, llm_provider, model, map, legacy\(allowSettings ? ", settings" : "")}")
        }
        func opt(_ k: String) -> String? { obj[k] as? String }
        return OpenRouterPinMap.RoutingBasis(activeProfile: opt("active_profile"), llmProvider: opt("llm_provider"),
                                             effectiveModel: opt("model"), mapTag: map, legacyRaw: opt("legacy"))
    }

    static func basisJSON(_ b: OpenRouterPinMap.RoutingBasis, settings: String? = nil) -> [String: Any] {
        var out: [String: Any] = ["map": b.mapTag]
        if let settings { out["settings"] = settings }
        if let v = b.activeProfile { out["active_profile"] = v }
        if let v = b.llmProvider { out["llm_provider"] = v }
        if let v = b.effectiveModel { out["model"] = v }
        if let v = b.legacyRaw { out["legacy"] = v }
        return out
    }

    @discardableResult
    private static func applyProvider(_ section: [String: Any], ownsLease: Bool = false, checkpoint: () throws -> Void = {},
                                      listing: OpenRouterProviderPin.HostListing? = nil,
                                      listingBasis: OpenRouterPinMap.RoutingBasis? = nil) throws -> OpenRouterProviderPin.PinOutcome? {
        guard let raw = nonEmptyString(section["profile"]),
              let profile = ProviderProfiles.Profile(rawValue: raw.lowercased()) else {
            throw APIError(code: "invalid_value",
                           message: "provider.profile must be opencode|openrouter|openai|custom|local")
        }
        if profile == .chatgpt {
            throw APIError(code: "native_login_required", message: "Configure ChatGPT with briglia subscription login/select. This client cannot edit OAuth profiles.")
        }
        // Hold the lease through all synchronous profile mutations. A probe
        // of daemonRunning alone has a check/write race with daemon startup.
        let affectsResponses = profile == .openai || section["protocol"] as? String == "responses"
            || ProviderProfiles.wireProtocol(profile) == .responses || ProviderProfiles.usesResponses
            || (profile == .opencode && OpenCodeGo.usesResponses(nonEmptyString(section["model"]) ?? ""))
        var lease: InstanceLease?
        if affectsResponses && !ownsLease {
            try StoragePaths.ensureRootsChecked()
            switch InstanceLease.acquire(label: "Responses profile configuration") {
            case .success(let held): lease = held
            case .failure: throw APIError(code: "agent_running", message: "Stop Briglia before changing a Responses profile through Setup API.")
            }
        }
        defer { lease?.release() }
        if section["remove"] as? Bool == true {
            try checkpoint()
            try removeProvider(profile)
            return nil
        }
        guard let model = nonEmptyString(section["model"]) else {
            throw APIError(code: "missing_field", message: "provider.model is required")
        }

        // Omitted api_key mirrors the wizard's "Enter keeps the saved key":
        // reuse the stored profile key, which was validated when stored.
        var apiKey = nonEmptyString(section["api_key"])
        if apiKey == nil {
            switch profile {
            case .chatgpt: throw APIError(code: "native_login_required", message: "Use subscription login")
            case .opencode: apiKey = nonEmptyString(KeychainHelper.load(key: ProviderProfiles.opencodeApiKeyKey))
            case .openrouter: apiKey = nonEmptyString(KeychainHelper.load(key: KeychainHelper.openRouterApiKeyKey))
            case .openai: apiKey = nonEmptyString(KeychainHelper.load(key: ProviderProfiles.openaiApiKeyKey))
            case .custom: apiKey = nonEmptyString(KeychainHelper.load(key: ProviderProfiles.customApiKeyKey))
            case .local: break
            }
        }
        if profile != .local, apiKey == nil {
            throw APIError(code: "missing_field",
                           message: "provider.api_key is required (no stored key to keep)")
        }

        var baseURL = nonEmptyString(section["base_url"])
        switch profile {
        case .custom:
            if baseURL == nil {
                baseURL = nonEmptyString(KeychainHelper.load(key: ProviderProfiles.customBaseURLKey))
            }
            guard baseURL != nil else {
                throw APIError(code: "missing_field", message: "provider.base_url is required")
            }
            if nonEmptyString(section["api_key"]) == nil,
               !ProviderAccounts.same(baseURL, KeychainHelper.load(key: ProviderProfiles.customBaseURLKey)) {
                throw APIError(code: "missing_field", message: ProviderAccounts.endpointChange)
            }
        case .local:
            if baseURL == nil {
                baseURL = nonEmptyString(KeychainHelper.load(key: KeychainHelper.lmStudioBaseURLKey))
            }
            guard baseURL != nil else {
                throw APIError(code: "missing_field", message: "provider.base_url is required")
            }
        case .chatgpt: throw APIError(code: "native_login_required", message: "Use subscription login")
        case .opencode, .openrouter, .openai:
            baseURL = nil  // fixed endpoints
        }
        // The key rule (KeyedHTTP, as `server.save` has it): a custom
        // endpoint that will receive a key must be https or on the user's
        // own network, or nothing is saved.
        if profile == .custom, let base = baseURL, let key = apiKey, !key.isEmpty, !ProviderServers.keySafe(base) {
            throw APIError(code: "insecure_address", message: KeyedHTTP.addressRefusalMessage)
        }

        // Vision state: explicit wins; the OpenCode catalog fills it for
        // known models; anything else defaults to vision (owner decision,
        // 2026-09-23: text-only models are the exception now, so a caller
        // that says nothing gets native images, like the wizard's default).
        // Absent and malformed are different: only an absent field takes a
        // default. A present value must be a real JSON boolean ("true", 1,
        // null are refused before anything is saved), so a caller that
        // meant text-only can never silently get vision.
        let textOnly: Bool
        if let raw = section["text_only"] {
            guard BashTools.isJSONBoolean(raw), let explicit = raw as? Bool else {
                throw APIError(code: "invalid_value", message: "provider.text_only must be a boolean (true or false)")
            }
            textOnly = explicit
        } else if profile == .opencode,
                  let entry = OpenCodeGo.catalogEntry(for: model) {
            textOnly = entry.textOnly
        } else {
            textOnly = false
        }

        let requestedProtocol: ProviderWireProtocol?
        if let rawProtocol = section["protocol"] {
            guard let text = rawProtocol as? String, let parsed = ProviderWireProtocol(rawValue: text),
                  profile == .custom || (profile == .openai && parsed == .responses) else {
                throw APIError(code: "invalid_value", message: "protocol must be chatCompletions|responses; only custom profiles select a protocol")
            }
            requestedProtocol = parsed
        } else { requestedProtocol = nil }
        if profile == .openai || requestedProtocol == .responses || ProviderProfiles.wireProtocol(profile, model: model) == .responses {
            if profile == .custom { _ = try ResponsesAdapter.endpoint(baseURL ?? "") }
        }
        if let media = section["native_tool_media"], !(media is Bool) || profile != .custom {
            throw APIError(code: "invalid_value", message: "native_tool_media must be a boolean for a custom Responses profile")
        }
        let protocolForSave = requestedProtocol ?? ProviderProfiles.wireProtocol(profile, model: model)
        // Responses also supports models without a reasoning parameter. Only
        // send an effort explicitly requested by the owner; no model-name sniff.
        // OpenCode Go keeps its "high" default on every model: its Responses
        // models (Luna) take high, and the wizard saves the same.
        let effort: String? = profile == .local ? nil
            : (nonEmptyString(section["effort"]) ?? (protocolForSave == .responses && profile != .opencode ? nil : "high"))
        try checkpoint()
        var hostPin: OpenRouterProviderPin.PinOutcome?
        do {
            if profile == .openrouter {
                // Model, host pin and (computed) activation commit together
                // in one locked write.
                let saved = try OpenRouterProviderPin.saveOpenRouterProfile(apiKey: apiKey, model: model, effort: effort, textOnly: textOnly,
                                                                            listing: listing, presetHostPin: try presetHostPinFlag(section),
                                                                            activate: section["activate"] as? Bool, expected: try expectedBasis(section["expected_basis"]),
                                                                            expectedSettings: try expectedSettings(section["expected_basis"]),
                                                                            listingBasis: listingBasis)
                hostPin = saved.outcome
                return hostPin
            } else {
                try ProviderProfiles.saveProfile(profile, apiKey: profile == .local ? nil : apiKey,
                                                 baseURL: baseURL, model: model,
                                                 effort: effort, textOnly: textOnly, wireProtocol: requestedProtocol,
                                                 nativeToolMedia: section["native_tool_media"] as? Bool)
            }
        } catch let error as APIError { throw error
        } catch is CancellationError { throw CancellationError()
        } catch let refusal as OpenRouterProviderPin.PendingLegacyRefusal {
            throw APIError(code: "pending_legacy_pin", message: refusal.localizedDescription)
        } catch let stale as OpenRouterProviderPin.StaleBasis {
            throw APIError(code: "stale", message: stale.reason)
        } catch let capacity as OpenRouterPinMap.PinMapError {
            throw APIError(code: "invalid_value", message: capacity.localizedDescription)
        } catch { throw saveFailed(error) }

        // Default mirrors the wizard's activateAfterConfiguring: the first
        // configured provider becomes active automatically, and re-saving
        // the ACTIVE profile re-activates so edits reach the runtime slots.
        // A Settings edit of a non-active profile does not hijack the
        // runtime unless it asks (activate: true).
        let current = ProviderProfiles.activeProfile()
        let activate = (section["activate"] as? Bool) ?? (current == nil || current == profile)
        if activate {
            do { try ProviderProfiles.activate(profile) } catch {
                throw APIError(code: "activation_failed",
                               message: ProviderProfiles.describeActivationError(error))
            }
        }
        return hostPin
    }

    /// Explicit OpenRouter host decisions for one model (the menu's
    /// per-model host toggle): `{model, expected_basis, choice:
    /// "pin"|"automatic"|"reset_default"|"forget", hosts?, host_listing?}`.
    /// The legacy `{set_if_unset}`/`{release_if}` forms are refused: the
    /// pin is per model now and every write needs the caller's basis.
    /// Returns whether it wrote, and whether an unreadable map was backed
    /// up and recreated by the write.
    private static func applyOpenRouterPin(_ section: [String: Any]) throws -> (Bool, Bool) {
        guard Set(section.keys).isSubset(of: ["model", "expected_basis", "choice", "hosts", "host_listing"]),
              let model = nonEmptyString(section["model"]), OpenRouterPinMap.isValidModelID(model),
              let choiceRaw = section["choice"] as? String else {
            throw APIError(code: "invalid_value", message: "openrouter_pin takes {model, expected_basis, choice, hosts?, host_listing?}")
        }
        guard let expected = try expectedBasis(section["expected_basis"]) else {
            throw APIError(code: "missing_field", message: "openrouter_pin.expected_basis is required")
        }
        let choice: OpenRouterProviderPin.HostChoice
        switch choiceRaw {
        case "pin":
            guard let list = section["hosts"] as? [String], !list.isEmpty, list.count <= OpenRouterPinMap.maxHosts else {
                throw APIError(code: "invalid_value", message: "openrouter_pin.hosts must be 1–\(OpenRouterPinMap.maxHosts) slugs")
            }
            choice = .pin(try list.map { item in
                guard let slug = OpenRouterProviderPin.normalizedSlug(item) else {
                    throw APIError(code: "invalid_value", message: "\"\(item)\" is not an OpenRouter provider slug")
                }
                return slug
            })
        case "automatic": choice = .automatic
        case "reset_default": choice = .reset
        case "forget": choice = .forget
        default: throw APIError(code: "invalid_value", message: "openrouter_pin.choice must be pin|automatic|reset_default|forget")
        }
        var listing: OpenRouterProviderPin.HostListing?
        if let raw = section["host_listing"] {
            guard let object = raw as? [String: Any], let parsed = OpenRouterProviderPin.HostListing(json: object) else {
                throw APIError(code: "invalid_value", message: "openrouter_pin.host_listing must be {model, endpoints} or {model, error}")
            }
            listing = parsed
        }
        let before = KeychainHelper._testWriteCount
        let commit: OpenRouterProviderPin.HostCommit
        do {
            commit = try OpenRouterProviderPin.commitHostChoice(model: model, choice: choice, listing: listing, expected: expected)
        } catch let stale as OpenRouterProviderPin.StaleBasis {
            throw APIError(code: "stale", message: stale.reason)
        } catch let e as OpenRouterPinMap.PinMapError {
            throw APIError(code: "invalid_value", message: e.localizedDescription, detail: e == .capacity ? "hosts_full" : nil)
        } catch is CancellationError { throw CancellationError()
        } catch { throw saveFailed(error) }
        return (KeychainHelper._testWriteCount != before, commit.recovered)
    }

    /// Named servers (ProviderServers): `{action: save|use|remove, id?, name,
    /// base_url, api_key?, model, text_only?, effort?, protocol?,
    /// native_tool_media?, activate?}`. Omitted api_key keeps the saved key
    /// when the address is unchanged; "" means the server needs no key. The
    /// ACTIVE server can't be removed; editing it applies at once.
    private static func applyServer(_ section: [String: Any], ownsLease: Bool = false, checkpoint: () throws -> Void = {}) throws {
        let action = nonEmptyString(section["action"]) ?? "save"
        let id = nonEmptyString(section["id"])
        let snapshot = KeychainHelper.loadSnapshot()
        let target = id.flatMap { id in ProviderServers.list(snapshot)?.first { $0.id == id } }
        let affectsResponses = ProviderProfiles.usesResponses || target?.responses == true
            || section["protocol"] as? String == ProviderWireProtocol.responses.rawValue
        var lease: InstanceLease?
        if affectsResponses && !ownsLease {
            try StoragePaths.ensureRootsChecked()
            switch InstanceLease.acquire(label: "Responses server configuration") {
            case .success(let held): lease = held
            case .failure: throw APIError(code: "agent_running", message: "Stop Briglia before changing a Responses server through Setup API.")
            }
        }
        defer { lease?.release() }
        func run(_ body: () throws -> Void) throws {
            do { try body() } catch let failure as ProviderServers.Failure {
                let code: String
                switch failure {
                case .damaged: code = "servers_damaged"
                case .notFound: code = "not_found"
                case .active: code = "server_active"
                case .full: code = "servers_full"
                case .invalid: code = "invalid_value"
                }
                throw APIError(code: code, message: failure.message)
            } catch let error as APIError { throw error } catch { throw saveFailed(error) }
        }
        switch action {
        case "use":
            guard let id else { throw APIError(code: "missing_field", message: "server.id is required") }
            try checkpoint()
            try run { try ProviderServers.use(id) }
        case "remove":
            guard let id else { throw APIError(code: "missing_field", message: "server.id is required") }
            try checkpoint()
            try run { try ProviderServers.remove(id) }
        case "save":
            guard let name = section["name"] as? String else { throw APIError(code: "missing_field", message: "server.name is required") }
            guard let base = nonEmptyString(section["base_url"]) else { throw APIError(code: "missing_field", message: "server.base_url is required") }
            guard let model = nonEmptyString(section["model"]) else { throw APIError(code: "missing_field", message: "server.model is required") }
            var textOnly = target?.textOnly ?? false
            if let raw = section["text_only"] {
                guard BashTools.isJSONBoolean(raw), let explicit = raw as? Bool else {
                    throw APIError(code: "invalid_value", message: "server.text_only must be a boolean (true or false)")
                }
                textOnly = explicit
            }
            if let raw = section["api_key"], !(raw is String) { throw APIError(code: "invalid_value", message: "server.api_key must be a string") }
            if let raw = section["activate"], !BashTools.isJSONBoolean(raw) { throw APIError(code: "invalid_value", message: "server.activate must be a boolean") }
            if let raw = section["native_tool_media"], !BashTools.isJSONBoolean(raw) { throw APIError(code: "invalid_value", message: "server.native_tool_media must be a boolean") }
            let input = ProviderServers.Input(id: id, name: name, baseURL: base, apiKey: section["api_key"] as? String, model: model,
                                              effort: nonEmptyString(section["effort"]), textOnly: textOnly,
                                              wireProtocol: nonEmptyString(section["protocol"]),
                                              nativeToolMedia: section["native_tool_media"] as? Bool,
                                              activate: section["activate"] as? Bool ?? false)
            try checkpoint()
            try run { try ProviderServers.save(input) }
        default:
            throw APIError(code: "invalid_value", message: "server.action must be save|use|remove")
        }
    }

    /// The companion app Settings screen's delete path:
    /// forget a profile's stored configuration. The ACTIVE profile is
    /// refused — Briglia cannot run without a main agent, so the caller must
    /// activate another profile first.
    private static func removeProvider(_ profile: ProviderProfiles.Profile) throws {
        guard ProviderProfiles.activeProfile() != profile else {
            throw APIError(code: "profile_active",
                           message: "\(profile.rawValue) is the active provider — activate "
                           + "another profile before removing it")
        }
        var changes: [String: String?] = [:]
        switch profile {
        case .chatgpt: throw APIError(code: "native_login_required", message: "Use subscription logout")
        case .openai:
            changes[ProviderProfiles.openaiApiKeyKey] = String?.none
            changes[ProviderProfiles.openaiModelKey] = String?.none
            changes[ProviderProfiles.openaiEffortKey] = String?.none
            changes[ProviderProfiles.openaiTextOnlyKey] = String?.none
        case .opencode:
            changes[ProviderProfiles.opencodeApiKeyKey] = String?.none
            changes[ProviderProfiles.opencodeModelKey] = String?.none
            changes[ProviderProfiles.opencodeReasoningEffortKey] = String?.none
            changes[ProviderProfiles.opencodeTextOnlyKey] = String?.none
        case .openrouter:
            changes[KeychainHelper.openRouterApiKeyKey] = String?.none
            changes[KeychainHelper.openRouterModelKey] = String?.none
            changes[KeychainHelper.openRouterReasoningEffortKey] = String?.none
            changes[ProviderProfiles.openrouterTextOnlyKey] = String?.none
            // Per-model hosts, the legacy single pin and any corrupt-map
            // backup go in the same write: a later setup starts clean.
            changes[OpenRouterPinMap.storageKey] = String?.none
            if !OpenRouterPinMap.broken(18) { changes[OpenRouterPinMap.legacyKey] = String?.none }
            changes[OpenRouterPinMap.corruptBackupKey] = String?.none
        case .custom:
            changes[ProviderProfiles.customProtocolKey] = String?.none
            changes[ProviderProfiles.customNativeMediaKey] = String?.none
            changes[ProviderProfiles.customBaseURLKey] = String?.none
            changes[ProviderProfiles.customApiKeyKey] = String?.none
            changes[ProviderProfiles.customModelKey] = String?.none
            changes[ProviderProfiles.customReasoningEffortKey] = String?.none
            changes[ProviderProfiles.customTextOnlyKey] = String?.none
        case .local:
            changes[KeychainHelper.lmStudioBaseURLKey] = String?.none
            changes[KeychainHelper.lmStudioModelKey] = String?.none
            changes[ProviderProfiles.localTextOnlyKey] = String?.none
        }
        do { try KeychainHelper.saveBatch(changes) } catch { throw saveFailed(error) }
    }

    /// Wizard step 2's exact fan-out, as one atomic batch: a single OpenAI
    /// key powers web research, voice, image generation and OCR.
    /// remove:true deletes the key from all three slots it fans out to; the
    /// provider selections stay (harmless without a key — the web-search
    /// resolver and voice/image paths degrade to their keyless behavior).
    private static func applyOpenAI(_ section: [String: Any]) throws {
        if section["remove"] as? Bool == true {
            do {
                try KeychainHelper.saveBatch([
                    KeychainHelper.webSearchOpenAIApiKeyKey: String?.none,
                    KeychainHelper.openAITranscriptionApiKeyKey: String?.none,
                    KeychainHelper.openAIImageApiKeyKey: String?.none,
                ])
            } catch { throw saveFailed(error) }
            return
        }
        guard let key = nonEmptyString(section["api_key"]) else {
            throw APIError(code: "missing_field", message: "openai.api_key is required")
        }
        do {
            try KeychainHelper.saveBatch([
                KeychainHelper.webSearchOpenAIApiKeyKey: key,
                KeychainHelper.voiceTranscriptionProviderKey: VoiceTranscriptionProvider.openAI.rawValue,
                KeychainHelper.openAITranscriptionApiKeyKey: key,
                KeychainHelper.imageGenerationProviderKey: ImageGenerationProvider.openAI.rawValue,
                KeychainHelper.openAIImageApiKeyKey: key,
                KeychainHelper.visionPreprocessorBackendKey: "openai",
            ])
        } catch { throw saveFailed(error) }
        try saveWebBackend(WebSearchBackend.openai.rawValue)
    }

    /// /websearch's choice: secrets.json (plan B.4) plus the preference
    /// mirror for a downgraded binary (recorded, not written, while a change
    /// is being prepared).
    static func saveWebBackend(_ raw: String) throws {
        do { try KeychainHelper.save(key: WebSearchBackend.secretsSelectionKey, value: raw) } catch { throw saveFailed(error) }
        if let capture = SettingsCapture.current, !capture.readOnly {
            capture.recordWebBackendMirror(raw)
        } else {
            defaults.set(raw, forKey: WebSearchBackend.selectionKey)
        }
    }

    private static func applySimpleKey(
        _ section: [String: Any], storageKey: String, sectionName: String
    ) throws {
        if section["remove"] as? Bool == true {
            do { try KeychainHelper.delete(key: storageKey) } catch { throw saveFailed(error) }
            return
        }
        guard let key = nonEmptyString(section["api_key"]) else {
            throw APIError(code: "missing_field", message: "\(sectionName).api_key is required")
        }
        do { try KeychainHelper.save(key: storageKey, value: key) } catch { throw saveFailed(error) }
    }

    private static func applyIdentity(_ section: [String: Any]) throws {
        if section["remove"] as? Bool == true {
            do { try KeychainHelper.delete(key: KeychainHelper.userNameKey) } catch {
                throw saveFailed(error)
            }
            return
        }
        guard let name = nonEmptyString(section["user_name"]) else {
            throw APIError(code: "missing_field", message: "identity.user_name is required")
        }
        // The assistant's own name defaults to "Bree" (same as the wizard) but
        // a name the user chose (menu, /assistantname, MULTI_ASSISTANT_PLAN
        // §28.2) is never overwritten by saving the user's name.
        var batch: [String: String?] = [KeychainHelper.userNameKey: name]
        if AssistantProfile.isDefault, !CoordinationMode.multi,
           (KeychainHelper.load(key: KeychainHelper.assistantNameKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            batch[KeychainHelper.assistantNameKey] = AssistantName.defaultName
        }
        do {
            try KeychainHelper.saveBatch(batch)
        } catch { throw saveFailed(error) }
    }

    /// `{"assistant": {"name": "Work", "character": "ginger"}}`: the
    /// assistant's own name (§28.2) and, optionally, its character, both
    /// unique among the assistants on this computer. A running assistant
    /// saves them itself, like every other setting.
    private static func applyAssistantName(_ section: [String: Any]) throws {
        guard let name = nonEmptyString(section["name"]) else {
            throw APIError(code: "missing_field", message: "assistant.name is required")
        }
        var character: AssistantCharacter?
        if let raw = section["character"] {
            guard let known = (raw as? String).flatMap(AssistantCharacter.init(rawValue:)) else {
                throw APIError(code: "invalid_value", message: "assistant.character is not one of the characters")
            }
            character = known
        }
        do { try AssistantName.set(name, character: character) } catch let refusal as AssistantName.Refusal {
            throw APIError(code: "name_refused", message: refusal.description)
        } catch { throw identityRefused(error) }
    }

    /// A bot change through setup-api (menu, phone app) inside a running
    /// assistant with several assistants set up: the running poller keeps the
    /// old bot until a restart, so the change goes through /switchbot, whose
    /// cutover is coordinated (MULTI_ASSISTANT_PLAN §5.6).
    static let liveBotChangeMessage = "Change this assistant's Telegram bot with /switchbot <new token> in its current chat, or stop it and change it here. / Cambia il bot Telegram di questo assistente con /switchbot <nuovo token> nella sua chat, oppure fermalo e cambialo qui."

    private static func identityRefused(_ error: Error) -> APIError {
        if let api = error as? APIError { return api }
        if error is IdentityChange.Refusal || error is AssistantRegistry.RegistryError {
            return APIError(code: "identity_refused", message: "\(error)")
        }
        return saveFailed(error)
    }

    private static func applyTelegram(_ section: [String: Any], pairingReceipt: String? = nil, guardValue: TelegramRemoveGuard? = nil) throws {
        // (0.2.80) The guarded removal is the `telegram-remove` verb (an
        // older binary refuses it); here the guard fields are refused, so
        // the unguarded form is never used by mistake.
        if section["expect_masked_token"] != nil || section["keep_a_way"] != nil {
            throw APIError(code: "invalid_value", message: "expect_masked_token and keep_a_way go with setup-api telegram-remove, not apply")
        }
        if section["remove"] as? Bool == true {
            // Removing the bot of a running assistant with several assistants
            // set up: its poller keeps the bot until a restart (S2-3 extended
            // to removal, Codex stage-2 R4).
            if IdentityChange.processMode == .assistant, CoordinationMode.multi {
                throw APIError(code: "use_switchbot", message: "Stop this assistant before removing its Telegram bot. / Ferma questo assistente prima di rimuovere il suo bot Telegram.")
            }
            // (0.2.80, `telegram-remove`) The removal's guards. Here only the
            // displayed mask, for an early `bot_changed`; the remaining way
            // is decided once, at the settings writer's decision point, on
            // the store as the change would leave it.
            if let guardValue {
                var store: [String: String] = [:]
                if let token = KeychainHelper.load(key: KeychainHelper.telegramBotTokenKey) { store[KeychainHelper.telegramBotTokenKey] = token }
                if let refused = guardValue.maskRefusal(store) { throw APIError(code: refused.code, message: refused.message) }
                SettingsCapture.current?.recordTelegramRemoveGuard(guardValue)
            }
            do {
                try IdentityChange.apply(kind: .bot, rawValue: nil) {
                    try KeychainHelper.saveBatch([
                        KeychainHelper.telegramBotTokenKey: String?.none,
                        KeychainHelper.telegramChatIdKey: String?.none,
                        KeychainHelper.telegramPairOperationKey: String?.none,
                    ])
                }
            } catch { throw identityRefused(error) }
            return
        }
        guard let token = nonEmptyString(section["token"]) else {
            throw APIError(code: "missing_field", message: "telegram.token is required")
        }
        guard let chatId = nonEmptyString(section["chat_id"]) else {
            throw APIError(code: "missing_field", message: "telegram.chat_id is required")
        }
        switch TelegramPairing.parseChatId(chatId) {
        case .success:
            break
        case .failure(.notNumeric):
            throw APIError(code: "invalid_chat_id",
                           message: "chat_id must be numeric (letters mean it's a username — "
                           + "use @userinfobot to get the numeric ID)")
        case .failure(.notPrivate):
            throw APIError(code: "invalid_chat_id",
                           message: TelegramPairing.privateChatExplanation)
        }
        let current = KeychainHelper.load(key: KeychainHelper.telegramBotTokenKey)
        if IdentityChange.processMode == .assistant, CoordinationMode.multi,
           AssistantRegistry.normalize(.bot, current ?? "") != AssistantRegistry.normalize(.bot, token) {
            throw APIError(code: "use_switchbot", message: liveBotChangeMessage)
        }
        // A pairing session's receipt (host contract): the operation id
        // goes into the SAME batch as the bot and the chat, so "this
        // attempt paired" is on disk exactly when the pairing is. It comes
        // from the session's own call, never from the request (a field the
        // request carries is ignored, as every unknown field always was). A
        // pairing saved any other way clears an older receipt in that batch.
        var batch: [String: String?] = [
            KeychainHelper.telegramBotTokenKey: token,
            KeychainHelper.telegramChatIdKey: chatId,
        ]
        if let operation = pairingReceipt, TelegramPairSession.validOperation(operation) {
            batch[KeychainHelper.telegramPairOperationKey] = operation
        } else if KeychainHelper.load(key: KeychainHelper.telegramPairOperationKey) != nil {
            batch[KeychainHelper.telegramPairOperationKey] = String?.none
        }
        do {
            try IdentityChange.apply(kind: .bot, rawValue: token) {
                try KeychainHelper.saveBatch(batch)
            }
        } catch { throw identityRefused(error) }
    }

    /// The body of `setup-api telegram-remove`: optional `expect_masked_token`
    /// (the masked token as `status` shows it) and `keep_a_way` (a JSON
    /// boolean); nothing else.
    static func telegramRemoveGuard(verbRequest object: [String: Any]) throws -> TelegramRemoveGuard {
        let unknown = Set(object.keys).subtracting(["expect_masked_token", "keep_a_way"])
        guard unknown.isEmpty else {
            throw APIError(code: "invalid_value", message: "telegram-remove takes only expect_masked_token and keep_a_way (not \(unknown.sorted().joined(separator: ", ")))")
        }
        var guardValue = TelegramRemoveGuard()
        if let raw = object["expect_masked_token"] {
            guard let text = raw as? String, !text.isEmpty, text.count <= 200 else {
                throw APIError(code: "invalid_value", message: "expect_masked_token must be the masked token as status shows it")
            }
            guardValue.expectMaskedToken = text
        }
        if let raw = object["keep_a_way"] {
            guard BashTools.isJSONBoolean(raw), let flag = raw as? Bool else {
                throw APIError(code: "invalid_value", message: "keep_a_way must be true or false")
            }
            if flag { guardValue.keepAWay = true }
        }
        return guardValue
    }

    private static func applyEmailCalendar(
        _ section: [String: Any], warnings: inout [String], checkpoint: () throws -> Void = {}
    ) async throws {
        guard let raw = nonEmptyString(section["provider"]) else {
            throw APIError(code: "invalid_value",
                           message: "email_calendar.provider must be none|agentmail")
        }
        guard let provider = EmailCalendarProvider(rawValue: raw) else {
            throw APIError(code: "invalid_value",
                           message: raw == "gws"
                           ? "Google email via gws was removed from Briglia; use agentmail or none"
                           : "email_calendar.provider must be none|agentmail")
        }
        switch provider {
        case .none:
            // remove_credentials severs email ACCESS via the canonical
            // /deleteuserdata wipe (EmailCredentialWipe): AgentMail key +
            // inbox and any leftover copy of the retired gws OAuth client.
            // Since gws was removed (2026-10-24) Briglia never touches
            // ~/.config/gws. Plain provider:none keeps credentials so
            // re-enabling is one tap.
            if section["remove_credentials"] as? Bool == true {
                // The inbox removal is an identity transaction (Codex stage-2
                // R4): refused while the profile's assistant runs (offline),
                // startup waits for it, the old inbox stays reserved until the
                // poller stopped (live hub: after the reload).
                let ticket: IdentityChange.Ticket
                do { ticket = try IdentityChange.begin(kind: .inbox, rawValue: nil) } catch { throw identityRefused(error) }
                var failures: [String] = []
                do {
                    try ticket.commit {
                        failures = EmailCredentialWipe.execute()
                        if !failures.isEmpty { throw APIError(code: "remove_failed", message: "credential removal incomplete: " + failures.joined(separator: "; ")) }
                    }
                } catch {
                    ticket.abort()
                    throw (error as? APIError) ?? identityRefused(error)
                }
                if IdentityChange.processMode == .assistant { IdentityChange.deferFinish(ticket) } else { ticket.finish() }
            } else {
                do {
                    try KeychainHelper.save(key: KeychainHelper.emailCalendarProviderKey,
                                            value: EmailCalendarProvider.none.rawValue)
                } catch { throw saveFailed(error) }
            }

        case .agentmail:
            var key = nonEmptyString(section["api_key"])
            if key == nil {
                key = nonEmptyString(KeychainHelper.load(key: KeychainHelper.agentMailApiKeyKey))
            }
            guard let key else {
                throw APIError(code: "missing_field",
                               message: "email_calendar.api_key is required for agentmail "
                               + "(no stored key to keep)")
            }
            // Same as the wizard: capture the inbox address from a live
            // probe when reachable; an offline probe is nonfatal.
            let (failure, inboxes) = await AgentMailService.probeKey(key)
            try checkpoint()   // after the await, before any write
            var changes: [String: String?] = [
                KeychainHelper.agentMailApiKeyKey: key,
                KeychainHelper.emailCalendarProviderKey: EmailCalendarProvider.agentmail.rawValue,
            ]
            if let inbox = inboxes.first {
                changes[KeychainHelper.agentMailInboxAddressKey] = inbox
            }
            try checkpoint()   // immediately before the saveBatch
            if let inbox = inboxes.first {
                // One inbox per assistant (D9): reserved, written at commit,
                // the old inbox released after the poller moved (§5.6).
                let ticket: IdentityChange.Ticket
                do { ticket = try IdentityChange.begin(kind: .inbox, rawValue: inbox) } catch { throw identityRefused(error) }
                do {
                    try checkpoint()
                    try ticket.commit { try KeychainHelper.saveBatch(changes) }
                } catch {
                    ticket.abort()
                    throw (error as? CheckpointRevoked).map { _ in error } ?? identityRefused(error)
                }
                if IdentityChange.processMode == .assistant { IdentityChange.deferFinish(ticket) } else { ticket.finish() }
            } else {
                do { try KeychainHelper.saveBatch(changes) } catch { throw saveFailed(error) }
            }
            if let failure {
                warnings.append("agentmail: could not list inboxes (\(failure)) — continuing; "
                                + "Briglia retries at runtime")
            }
            if section["install_cli"] as? Bool == true, !AgentMailService.agentMailBrokerInstalled() {
                try checkpoint()   // immediately before the install
                if let installFailure = await AgentMailService.installAgentMailBinary() {
                    warnings.append("agentmail CLI install failed: \(installFailure) — inbox "
                                    + "alerts and context still work; retry the install later")
                }
            }

        }
    }

    // MARK: service

    static func service(_ request: [String: Any]) async -> [String: Any] {
        if let refusal = migrationRefusal() { return refusal }
        #if os(Linux)
        // This verb writes and removes the first assistant's service.
        guard AssistantProfile.isDefault else {
            return errorResponse(code: "first_assistant_only",
                                 message: "setup-api service belongs to the first assistant; use "
                                 + "`\(AssistantProfile.commandPrefix) service install|status|uninstall`")
        }
        let action = nonEmptyString(request["action"])
        let wantScripts = request["keepawake_script"] as? Bool == true
        var payload: [String: Any]
        switch action {
        case "install":
            guard TelegramConfig.reachable() else {
                return errorResponse(code: "telegram_required",
                                     message: "nobody could write to the service: "
                                     + "apply the telegram section or connect a phone first")
            }
            // Non-interactive: a GUI has no terminal to lend sudo, so the
            // linger root-fallback is skipped; the response carries the
            // exact command for the caller to run under its own sudo.
            let ok = AgentServiceSupport.installUserService(interactiveSudoFallback: false)
            payload = ok ? base(ok: true)
                : errorResponse(code: "install_failed",
                                message: "service installation failed — see the stderr log")
            if ok, AgentServiceSupport.systemdUserSessionAvailable(),
               !AgentServiceSupport.lingerEnabled() {
                payload["linger_command"] = "sudo loginctl enable-linger \(NSUserName())"
            }
        case "uninstall":
            // Checked, best-effort, and RETRY-SAFE: none of the steps is
            // gated on the unit FILE existing (Codex, 2026-08-27 round 2 —
            // if a first attempt removed the file but disable/daemon-reload
            // failed, a file-gated retry skipped the remaining cleanup and
            // reported success while a stale unit stayed loaded). Every
            // step always runs; "unit doesn't exist" answers count as the
            // step's idempotent success, real failures are named.
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let unitPath = AgentServiceSupport.userUnitDirectory(home: home)
                + "/" + AgentServiceSupport.userUnitName
            // No unit file and no reachable systemd user bus: we cannot
            // confirm whether a previously loaded service was stopped and
            // unloaded (Codex round 3 — a retry in this state after a
            // partial first attempt would otherwise claim success over a
            // possibly still-loaded unit). Report unverified, not success;
            // a genuinely never-installed container gets the same honest
            // answer, and the message says why it is safe there.
            if !FileManager.default.fileExists(atPath: unitPath),
               !AgentServiceSupport.systemdUserSessionAvailable() {
                payload = errorResponse(
                    code: "unverified",
                    message: "no unit file remains, but no systemd user bus is reachable "
                    + "from here, so a previously loaded service (if any) could not be "
                    + "verified stopped — re-run from a normal login session; if the "
                    + "service was never installed there is nothing left to do")
                payload["service"] = serviceStatusBlock()
                if wantScripts { attachWakelockScripts(&payload) }
                return payload
            }
            var stepFailures: [String] = []
            let disable = AgentServiceSupport.run(
                "systemctl", ["--user", "disable", "--now", AgentServiceSupport.userUnitName])
            let disableUnknownUnit = disable.output.contains("does not exist")
                || disable.output.contains("not-found")
                || disable.output.contains("not loaded")
            if disable.status != 0 && !disableUnknownUnit {
                stepFailures.append("disable --now: \(disable.output.isEmpty ? "exit \(disable.status)" : disable.output)")
            }
            if FileManager.default.fileExists(atPath: unitPath) {
                do { try FileManager.default.removeItem(atPath: unitPath) } catch {
                    stepFailures.append("remove \(unitPath): \(error.localizedDescription)")
                }
            }
            let reload = AgentServiceSupport.run("systemctl", ["--user", "daemon-reload"])
            if reload.status != 0 {
                stepFailures.append("daemon-reload: \(reload.output.isEmpty ? "exit \(reload.status)" : reload.output)")
            }
            payload = stepFailures.isEmpty ? base(ok: true)
                : errorResponse(code: "uninstall_failed",
                                message: stepFailures.joined(separator: "; "))
            // wakelock is script-only (root) — see keepawake_script
        case "restart":
            let result = AgentServiceSupport.run(
                "systemctl", ["--user", "restart", AgentServiceSupport.userUnitName])
            guard result.status == 0 else {
                return errorResponse(code: "restart_failed",
                                     message: result.output.isEmpty
                                     ? "systemctl --user restart failed" : result.output)
            }
            // `systemctl restart` returning 0 only means the start job was
            // queued (Type=simple: "started" = exec'd) — a daemon that dies
            // immediately still reported success here. Settle, then verify
            // the unit is actually active; anything else is an honest
            // failure, not a success with a broken daemon behind it.
            Thread.sleep(forTimeInterval: 2.0)
            let state = AgentServiceSupport.run(
                "systemctl", ["--user", "is-active", AgentServiceSupport.userUnitName]).output
            if !restartLeftUnitHealthy(isActiveOutput: state) {
                var unhealthy = errorResponse(
                    code: "restart_unhealthy",
                    message: "the service restarted but is '\(state)' instead of 'active' — "
                    + "the daemon likely crashed on startup; check "
                    + "`journalctl --user -u \(AgentServiceSupport.userUnitName) -n 40`")
                unhealthy["service"] = serviceStatusBlock()
                if wantScripts { attachWakelockScripts(&unhealthy) }
                return unhealthy
            }
            payload = base(ok: true)
        case nil:
            guard wantScripts else {
                return errorResponse(code: "missing_field",
                                     message: "service needs an 'action' (install|uninstall|restart) "
                                     + "or keepawake_script:true")
            }
            payload = base(ok: true)
        default:
            return errorResponse(code: "invalid_value",
                                 message: "unknown service action '\(action!)'")
        }
        payload["service"] = serviceStatusBlock()
        if wantScripts { attachWakelockScripts(&payload) }
        return payload
        #else
        _ = request
        return errorResponse(code: "unsupported_platform",
                             message: "`briglia setup-api service` manages a systemd service — Linux "
                             + "only; on macOS run `briglia daemon` in a terminal")
        #endif
    }

    /// Pure verdict for the post-restart health probe, selftest-covered on
    /// every platform. Only a settled "active" counts: "activating" two
    /// seconds after a restart means the first exec already died and
    /// systemd is cycling (RestartSec=5), "failed"/"inactive" speak for
    /// themselves.
    static func restartLeftUnitHealthy(isActiveOutput: String) -> Bool {
        isActiveOutput.trimmingCharacters(in: .whitespacesAndNewlines) == "active"
    }

    // MARK: identity migration (rename plan §4.2 — explicit, never implicit)

    /// Read-only detection for the status payload: the companion app shows
    /// its consent flow and calls the `migrate` verb; nothing here writes.
    static func migrationBlock() -> [String: Any] {
        let status = IdentityMigration.status()
        var block: [String: Any] = [
            "needed": status.pending,
            "conflict": status.conflict,
            "old_roots_present": status.oldRootsPresent,
            "new_roots_present": status.newRootsPresent,
            "recovery_command": IdentityMigration.recoveryCommand,
        ]
        if let state = status.journalState {
            block["journal_state"] = state
            block["in_progress"] = status.migrationRunning
            block["new_install_ready"] = status.newInstallReady
        }
        return block
    }

    /// Mutating verbs refuse while a migration is pending: writing the new
    /// roots now would mask detection and strand the old install.
    static func migrationRefusal() -> [String: Any]? {
        let status = IdentityMigration.status()
        guard status.pending else { return nil }
        return errorResponse(code: "migration_needed",
                             message: IdentityMigration.pendingMessage(status))
    }

    /// The explicit migration, as a setup-api verb for GUI frontends. Same
    /// engine and spec as `briglia migrate`; the response carries the
    /// engine's outcome verbatim.
    static func migrate(_ request: [String: Any]) -> [String: Any] {
        let rollback = request["rollback"] as? Bool ?? false
        let status = IdentityMigration.status()
        guard status.pending else {
            var payload = base(ok: true)
            payload["outcome"] = "nothing_to_do"
            payload["migration"] = migrationBlock()
            return payload
        }
        var log: [String] = []
        let outcome = MigrationEngine.run(spec: IdentityMigration.productionSpec(),
                                          mode: rollback ? .rollback : .auto) { log.append($0) }
        switch outcome {
        case .ok(let notes):
            var payload = base(ok: true)
            payload["outcome"] = rollback ? "rolled_back" : "migrated"
            payload["notes"] = notes
            payload["log"] = log
            payload["migration"] = migrationBlock()
            return payload
        case .refused(let why):
            var payload = errorResponse(code: "migration_refused", message: why)
            payload["log"] = log
            return payload
        case .corrupt(let why):
            var payload = errorResponse(code: "migration_journal_corrupt", message: why)
            payload["log"] = log
            return payload
        case .failed(let why):
            var payload = errorResponse(code: "migration_failed", message: why)
            payload["log"] = log
            return payload
        }
    }

    #if os(Linux)
    static func serviceStatusBlock() -> [String: Any] {
        var block: [String: Any] = ["supported": true]
        let unit = AgentServiceSupport.ownUnitName
        let installed = AgentServiceSupport.ownUnitInstalled
        block["unit_installed"] = installed
        let session = AgentServiceSupport.systemdUserSessionAvailable()
        block["systemd_user_session"] = session
        if installed && session {
            block["enabled"] = AgentServiceSupport.run(
                "systemctl", ["--user", "is-enabled", unit]).output
            block["active"] = AgentServiceSupport.run(
                "systemctl", ["--user", "is-active", unit]).output
        }
        if session {
            let linger = AgentServiceSupport.lingerEnabled()
            block["linger"] = linger
            // Served on EVERY status so a GUI can offer "enable start at
            // boot" at any time — not only in the moment right after
            // install (an interrupted first attempt must be resumable).
            if !linger {
                block["linger_command"] = "sudo loginctl enable-linger \(NSUserName())"
            }
        }
        if AgentServiceSupport.isUbuntuTouch() {
            let wlInstalled = AgentServiceSupport.wakelockUnitInstalled()
            block["wakelock_unit_installed"] = wlInstalled
            if wlInstalled {
                block["wakelock_active"] = AgentServiceSupport.run(
                    "systemctl", ["is-active", AgentServiceSupport.wakelockUnitName]).output
            }
        }
        return block
    }
    #endif

    static func attachWakelockScripts(_ payload: inout [String: Any]) {
        payload["wakelock_supported"] = AgentServiceSupport.wakeLockSupported()
        payload["wakelock_unit_text"] = AgentServiceSupport.wakelockUnitText()
        payload["wakelock_install_script"] = wakelockInstallScript()
        payload["wakelock_uninstall_script"] = wakelockUninstallScript()
    }

    // MARK: wakelock scripts (root steps the caller runs under its own sudo)
    //
    // The command sequence mirrors AgentServiceSupport.installWakelockService()
    // step for step and embeds the SAME unit text, so the two paths can never
    // drift. Emitted as scripts because a GUI collects the passcode itself
    // and runs `sudo -S sh <file>` — piping a password through ada into sudo
    // would add a process hop for zero benefit.

    // The read-only remount lives in an EXIT/signal trap installed right
    // after the rw remount succeeds: with `set -e`, a failing middle step
    // would otherwise exit the script with / left writable (the interactive
    // installWakelockService() already restores unconditionally).

    static func wakelockInstallScript() -> String {
        """
        #!/bin/sh
        # Briglia keep-awake unit installer (Ubuntu Touch). Run as root: sudo sh <this-file>
        set -e
        mount -o remount,rw /
        trap 'mount -o remount,ro / || echo "note: / stays read-write until reboot (busy)"' EXIT INT TERM HUP
        cat > \(AgentServiceSupport.wakelockUnitPath) <<'BRIGLIA_UNIT'
        \(AgentServiceSupport.wakelockUnitText())BRIGLIA_UNIT
        chmod 644 \(AgentServiceSupport.wakelockUnitPath)
        systemctl daemon-reload
        systemctl enable --now \(AgentServiceSupport.wakelockUnitName)
        """
    }

    static func wakelockUninstallScript() -> String {
        """
        #!/bin/sh
        # Briglia keep-awake unit removal (Ubuntu Touch). Run as root: sudo sh <this-file>
        set -e
        mount -o remount,rw /
        trap 'mount -o remount,ro / || echo "note: / stays read-write until reboot (busy)"' EXIT INT TERM HUP
        systemctl disable --now \(AgentServiceSupport.wakelockUnitName) || true
        rm -f \(AgentServiceSupport.wakelockUnitPath)
        systemctl daemon-reload
        """
    }
}

extension SetupAPICore {
    /// setup-api's `phone_app` status block (PHONE_MENU_DEFAULT_ON_PLAN
    /// §3.6): the saved choice always; the running owner's state and the
    /// pending flag only from the owner's own answer, else why it is absent.
    static func phoneAppStatus(_ answer: PhoneOwner.Answer) -> [String: Any] {
        let saved = PhoneAppSwitch.saved()
        var out: [String: Any] = ["saved": ["enabled": saved.on, "source": saved.source.rawValue] as [String: Any]]
        switch answer {
        case .state(let state):
            let running = state["running"] as? [String: Any] ?? [:]
            out["running"] = ["enabled": running["on"] as? Bool ?? false, "source": running["source"] as? String ?? ""] as [String: Any]
            out["pending"] = state["pending"] as? Bool ?? false
            out["owner"] = "running"
        case .notRunning: out["owner"] = "not_running"
        case .older: out["owner"] = "older"
        case .noAnswer: out["owner"] = "no_answer"
        case .unknown: out["owner"] = "unknown"
        }
        return out
    }
}
