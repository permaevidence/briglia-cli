#!/usr/bin/env python3
"""Deliberate breaks for the host contract (the Mac app's starter and the
CLI): `quit` and `quit_cancel` with the latest-attempt rule, the intent file,
the exit record, `host_status`, the recorded tool folders, `setup-api
discover`, the keep-awake setting and its read-back, `setup-api
telegram-pair` and its receipt, and the independent start of the supervisor
for other assistants. Each break is witnessed by the named check of
`__host-contract-selftest --only <group>`.

Method (as scripts/phone_menu_break_test.py): copy the tree to a scratch
directory, build once and require every group used to pass unmodified
(positive control), then apply one mutation at a time, rebuild incrementally,
run the group and require the NAMED check to be reported failed (a line
starting with the mark and the check's code), not merely a non-zero exit. A
mutation whose anchor is not found exactly once, or that does not compile,
counts as a failure. The repository is never modified (an interrupted run
leaves nothing to restore); every selftest runs offline, on loopback, with
temporary roots, under a private process name. The full output of a break
that was NOT caught is kept under ~/.cache/briglia-break-logs/host_contract/.

`--in-place` is for a machine short of disk: no copy and no second build
tree. Each mutation is applied to the repository's own file and built in its
own `.build`, and the file is put back whatever ends the run (an error, an
interrupt, SIGTERM, SIGHUP). It refuses to start unless `git` shows the
sources unmodified, records the file it is about to touch in
`.build/host-contract-break.restore` (a run that finds that record first puts
the file back with `git checkout`), verifies with `git` at the end that
nothing is modified, and rebuilds the unmodified tree before it returns.

The 0.2.78 release-verification breaks (HB200 on) are witnessed by other
selftests too (`__release-signing-selftest`, `__multi-assistant-selftest
--only upgrade|stage3`, `__update-notice-selftest --only service`), by the
installer's own test (`scripts/installer_signature_test.py`) and by one
smoke section (`scripts/smoke_section.py`): a witness command starting
`py:` is a shell line run in the tree, with `{binary}` replaced by the
freshly built binary's private-name link. Output lines are read without
their leading spaces (those suites indent their marks). A break may change
several places at once: its file is then a list of (file, old, new).

Start it as an ordinary user, not as root: root may write in every folder, so
the checks PL5 to PL9 do not run, and HB242, HB243 and HB246 would go unseen.
As root it refuses to start with one of them (choose others with --only).

Usage: python3 scripts/host_contract_break_test.py [--in-place | --keep-build DIR] [--only HB1,HB2] [--check-anchors] [--verbose]
"""
import argparse
import os
import shutil
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import break_matcher  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
MAC = sys.platform == "darwin"
H = "TelegramConcierge/Services/Host/"
QUIT = H + "HostQuit.swift"
INTENT = H + "HostIntent.swift"
CONTEXT = H + "HostContext.swift"
STORED = H + "HostStoredState.swift"
DISCOVER = H + "HostDiscover.swift"
STATUS = H + "HostStatus.swift"
LASTPATH = H + "LastPath.swift"
KEEP = "TelegramConcierge/Utilities/KeepAwake.swift"
SESSION = "TelegramConcierge/CLI/TerminalSession.swift"
MENU = "TelegramConcierge/CLI/Menu/MenuCommand.swift"
MAIN = "TelegramConcierge/CLI/AdaMain.swift"
UPGRADE = "TelegramConcierge/CLI/UpgradeService.swift"
SOLO = "TelegramConcierge/CLI/SoloPublication.swift"
CONTROL = "TelegramConcierge/Services/ConversationManager+ControlCommands.swift"
ASSISTANTS = "TelegramConcierge/CLI/AssistantControl.swift"
SCAN = H + "SupervisorScan.swift"
DETACH = "TelegramConcierge/CLI/DetachSpawn.swift"
PAIR = "TelegramConcierge/CLI/TelegramPairSession.swift"
SUPERVISOR = "TelegramConcierge/CLI/Supervisor.swift"
SETUPAPI = "TelegramConcierge/CLI/SetupAPICommand.swift"
MEMBER = "TelegramConcierge/CLI/MemberEntry.swift"
MENUWF = "TelegramConcierge/CLI/Menu/MenuWorkflow.swift"
READINESS = "TelegramConcierge/Services/ProviderReadiness.swift"
SECURITY = "TelegramConcierge/Services/SecurityStatus+Components.swift"
LANDING = "TelegramConcierge/Services/LandingAccess.swift"
SCRATCH = "TelegramConcierge/Services/ScratchDiskMonitor.swift"
AMBIENT = "TelegramConcierge/Services/ConversationManager+Ambient.swift"
PREP = "TelegramConcierge/Services/OpenRouterService+Preparation.swift"
MODELCMD = "TelegramConcierge/Services/ConversationManager+ModelCommands.swift"
DOCTOR = "TelegramConcierge/CLI/DoctorCommand.swift"
MINDEXPORT = "TelegramConcierge/Services/MindExportService.swift"
PRIVATESTORAGE = "TelegramConcierge/Utilities/PrivateStorage.swift"
SERVERS = "TelegramConcierge/Services/ProviderServers.swift"
KEYED = "TelegramConcierge/Services/KeyedHTTP.swift"
WIZARDIO = "TelegramConcierge/CLI/WizardIO.swift"
RESPAUX = "TelegramConcierge/Services/ResponsesAuxiliary.swift"
BROWSER = "TelegramConcierge/CLI/QuickSetup/BrowserSettingsWorkflow.swift"
CALLER = "TelegramConcierge/Services/Settings/SettingsCallerRequests.swift"
PENDING = "TelegramConcierge/Services/Settings/SettingsPendingStore.swift"
CLIENT = "TelegramConcierge/CLI/Settings/SettingsClient.swift"
PROVOPS = "TelegramConcierge/CLI/SetupAPIProviderOps.swift"
RVERIFY = "TelegramConcierge/CLI/ReleaseVerify.swift"
RSIGN = "TelegramConcierge/CLI/ReleaseSigning.swift"
JOURNAL = "TelegramConcierge/CLI/UpgradeJournal.swift"
COORD = "TelegramConcierge/CLI/UpgradeCoordinator.swift"
NOTICE = "TelegramConcierge/Services/UpdateNoticeService.swift"
INSTALLER = "scripts/get-briglia.sh"
SIGNING = "__release-signing-selftest"
MA_UPGRADE = "__multi-assistant-selftest --only upgrade"
MA_STAGE3 = "__multi-assistant-selftest --only stage3"
NOTICES = "__update-notice-selftest --only service"
INSTALLER_E2E = "py:python3 scripts/installer_signature_test.py e2e"
SMOKE_INTEGRATED = "py:python3 scripts/smoke_section.py {binary} integrated"
PACKSETUP = "TelegramConcierge/Services/ToolPacks/PackSetupAPI.swift"
PACKLAB = "TelegramConcierge/CLI/PackLabCommand.swift"
DEVISSUER = "TelegramConcierge/Services/SIWC/SIWCDevIssuer.swift"
SIWCAUTH = "TelegramConcierge/Services/SIWC/SIWCAuthClient.swift"
SIWCSIGNIN = "TelegramConcierge/Services/SIWC/SIWCSignIn.swift"
SIWCENDPOINT = "TelegramConcierge/Services/SIWC/SIWCEndpoint.swift"
SIWCLOGIN = "TelegramConcierge/Services/SIWC/SIWCStore+Login.swift"
SIWCREFRESH = "TelegramConcierge/Services/SIWC/SIWCStore+Refresh.swift"
PACKS_SETUP = "__packs-selftest --only packs.setup"
DEV_ISSUER = "__siwc-selftest --only dev-issuer"
LOGS = Path.home() / ".cache" / "briglia-break-logs" / "host_contract"


def group(name):
    return "__host-contract-selftest --only " + name


# (label, check code, file, old, new, selftest, macOS only)
BREAKS = [
    ("HB1 the intent is written before a conditional quit is decided", "QR6", QUIT,
     "        if request.instanceID != surface.instanceID { return .stale }\n",
     "        if surface.hosted, request.stop { _ = surface.writeStopIntent(request.attempt) }\n"
     "        if request.instanceID != surface.instanceID { return .stale }\n", group("quit"), False),
    ("HB2 a refusal writes the intent", "QR4", QUIT,
     '        if accepted { return .refused("closing") }\n',
     '        if accepted { _ = surface.writeStopIntent(request.attempt); return .refused("closing") }\n', group("quit"), False),
    ("HB3 the same attempt decides twice", "QR2", QUIT,
     "            if request.seq == kept.seq { return kept.decision }\n", "", group("quit"), False),
    ("HB4 a lost reply is treated as not accepted (the same attempt again is superseded)", "QS5", QUIT,
     "            if request.seq < kept.seq { return .superseded }\n",
     "            if request.seq <= kept.seq { return .superseded }\n", group("socket"), False),
    ("HB5 an older cancel replaces a newer decision", "QC3", QUIT,
     "            if seq < kept.seq { return .superseded }\n", "", group("quit"), False),
    ("HB6 a stop whose intent could not be written is accepted", "IF1", QUIT,
     '                return .refused("intent_write_failed")\n            }\n',
     "                break\n            }\n", group("quit"), False),
    ("HB50 a failed generation write is accepted over an existing `stopped`", "IF2", QUIT,
     '                return .refused("intent_write_failed")\n            }\n',
     '                if HostIntent.read().value?.desired != HostIntent.stopped { return .refused("intent_write_failed") }\n            }\n',
     group("quit"), False),
    ("HB7 a Briglia without a host writes the intent", "QR7n", QUIT,
     "        if surface.hosted, stop {\n", "        if stop {\n", group("quit"), False),
    ("HB8 an accepted stop over an existing `stopped` writes nothing", "IN3", INTENT,
     "        if let current, current.requestID == requestID, current.desired == stopped { return nil }\n",
     "        if let current, current.desired == stopped { return nil }\n", group("units"), False),
    ("HB9 a command (and with it /restart) runs after an accepted quit", "QS9", CONTROL,
     '        if HostQuit.shared.accepted, isCommand, token != "/status" {\n',
     '        if false, HostQuit.shared.accepted, isCommand, token != "/status" {\n', group("socket"), False),
    ("HB10 the exit record for a held lease is missing", "DL2", SESSION,
     "                    HostExitRecord.write(end.reason, detail: end.detail)\n",
     "", group("daemon"), False),
    ("HB11 the exit record for a signal is missing", "DS1", QUIT,
     "            HostExitRecord.write(.signal)\n", "            _ = 0\n", group("daemon"), False),
    ("HB12 the restart record is not written before the exec", "DS2", UPGRADE,
     "        HostExitRecord.write(.reexec)\n", "", group("daemon"), False),
    ("HB13 the new image leaves the restart record", "DA5", MAIN,
     "        HostExitRecord.clearReexecAtStart()\n", "", group("daemon"), False),
    ("HB14 the instance id is lost across the in-place restart", "DA4", CONTEXT,
     "        setenv(instanceKey, s.instanceID, 1)\n", "", group("daemon"), False),
    ("HB15 an independent Briglia inherits the host and instance variables", "HU5", CONTEXT,
     "        for key in allKeys { out.removeValue(forKey: key) }\n", "", group("units"), False),
    ("HB16 the supervisor is started with the assistant's environment", "SV4", ASSISTANTS,
     "        var env = HostContext.independentEnvironment()\n        env.removeValue(forKey: AssistantProfile.environmentKey)\n        env[AssistantProfile.experimentalKey] = \"1\"\n        p.environment = env\n        let log = supervisorLogURL(registryPaths)",
     "        var env = ProcessInfo.processInfo.environment\n        env.removeValue(forKey: AssistantProfile.environmentKey)\n        env[AssistantProfile.experimentalKey] = \"1\"\n        p.environment = env\n        let log = supervisorLogURL(registryPaths)",
     group("supervisor"), False),
    ("HB17 the supervisor is started as a direct child", "SV3", ASSISTANTS,
     '        ["__detach-spawn", "--", executable, "daemon", "--all", "--extras-only"]\n',
     '        ["__setsid-exec", "--", executable, "daemon", "--all", "--extras-only"]\n', group("supervisor"), False),
    ("HB19 the tool folders are recorded under a host", "LP7", LASTPATH,
     "        guard !HostContext.hostVariablePresent, environment[HostContext.hostKey] == nil,\n",
     "        guard environment[HostContext.hostKey] == nil,\n", group("socket"), False),
    ("HB20 a dropped entry is stored", "LP1", LASTPATH,
     "                out.dropped += 1\n", "                out.dropped += 1\n                out.entries.append(entry)\n", group("units"), False),
    ("HB21 discover migrates", "DI12", DISCOVER,
     "        let notKnown = HostStoredState.notKnown\n",
     "        let notKnown = HostStoredState.notKnown\n        ProviderProfiles.ensureMigrated()\n", group("discover"), False),
    ("HB22 discover creates the roots", "DI3", DISCOVER,
     "        let notKnown = HostStoredState.notKnown\n",
     "        let notKnown = HostStoredState.notKnown\n        StoragePaths.ensureRoots()\n", group("discover"), False),
    ("HB23 unreadable settings read as an empty store", "DN3", STORED,
     "            guard let store = try? JSONDecoder().decode([String: String].self, from: data) else { return .notKnown }\n",
     "            guard let store = try? JSONDecoder().decode([String: String].self, from: data) else { return .value([:]) }\n", group("discover"), False),
    ("HB24 the receipt is reported whenever Telegram is configured", "TP8", DISCOVER,
     "KeychainHelper.telegramPairOperationKey).map { $0 as Any } ?? NSNull()\n",
     "KeychainHelper.telegramPairOperationKey).map { $0 as Any } ?? (HostStoredState.telegramConfigured(store) ? \"configured\" as Any : NSNull())\n",
     group("telegram-pair"), False),
    ("HB25 the receipt is saved outside the batch", "TP12", PAIR,
     '        let result = await seams.apply(["telegram": ["token": token, "chat_id": candidate.chatId]], operation) {\n',
     "        try? KeychainHelper.save(key: KeychainHelper.telegramPairOperationKey, value: operation)\n"
     '        let result = await seams.apply(["telegram": ["token": token, "chat_id": candidate.chatId]], "") {\n', group("telegram-pair"), False),
    ("HB26 the keep-awake status is taken from the saved value", "KA6", KEEP,
     '        return ["wanted": wanted, "held": isHeld, "confirmed": confirmation().rawValue]\n',
     '        return ["wanted": wanted, "held": isHeld, "confirmed": (wanted as? Bool) == true ? "yes" : "no"]\n', group("keepawake"), True),
    ("HB27 a failed query reads as not held", "KA6", KEEP,
     "        guard let records = ownAssertions() else { return .unknown }\n",
     "        guard let records = ownAssertions() else { return .no }\n", group("keepawake"), True),
    ("HB28 the offline menu does not follow the switch", "KH2", MENU,
     "        KeepAwake.follow()\n        let runner = SetupJobRunner(secrets: [:])\n",
     "        KeepAwake.holdForProcessLifetime()\n        let runner = SetupJobRunner(secrets: [:])\n", group("keepawake"), True),
    ("HB29 the daemon does not follow the switch", "DK2", SESSION,
     '        KeepAwake.follow(reason: "Briglia is running")\n',
     '        KeepAwake.holdForProcessLifetime(reason: "Briglia is running")\n', group("daemon"), True),
    ("HB31 a stop is accepted on what the file shows without the lock", "IF7b", INTENT,
     "            return .failed\n        }\n        defer { lock.release() }\n",
     "            let seen = read().value\n            return seen?.desired == stopped ? .alreadyDone(counter: seen?.counter ?? 0) : .failed\n        }\n        defer { lock.release() }\n",
     group("quit"), False),
    ("HB32 a `stopped` left visible by this write's own unflushed rename is accepted", "IF9", INTENT,
     "            return .failed\n        } catch {\n",
     "            return .written(counter: next.counter)\n        } catch {\n", group("quit"), False),
    ("HB51 the same request id is accepted over its own generation without the folder flushed", "IF12", INTENT,
     "            guard !failFlushForTesting, dir.flush() else { return .failed }\n            return .alreadyDone",
     "            return .alreadyDone", group("quit"), False),
    ("HB33 admission is closed before the stop is decided", "QA5", QUIT,
     "        var counter: Int?\n        if surface.hosted, stop {\n",
     "        surface.closeAdmission()\n        var counter: Int?\n        if surface.hosted, stop {\n", group("socket"), False),
    ("HB34 a restart already on its way execs after an accepted quit", "QS16", QUIT,
     "    nonisolated static var refusesReexec: Bool { HostExitPlan.closing }\n",
     "    nonisolated static var refusesReexec: Bool { false }\n", group("socket"), False),
    ("HB49 a real restart held before its exec still execs after an accepted quit", "DR1", QUIT,
     "    nonisolated static var refusesReexec: Bool { HostExitPlan.closing }\n",
     "    nonisolated static var refusesReexec: Bool { false }\n", group("daemon"), False),
    ("HB35 a signal after an accepted quit is the second press (it forces, ahead of the reply)", "HU17", SESSION,
     "        quitAccepted ? .joinAcceptedQuit : .request\n",
     "        .request\n", group("units"), False),
    ("HB36 accepted connections survive the in-place exec", "DA5b", "TelegramConcierge/CLI/AppChatSocketServer.swift",
     "                    if Self.failCloexecForTesting || fcntl(fd, F_SETFD, FD_CLOEXEC) != 0 {\n",
     "                    if Self.failCloexecForTesting {\n", group("daemon"), False),
    ("HB37 a start refused at the entry gate leaves no record", "DL6", MAIN,
     '            HostExitRecord.write(.startFailed, detail: "entry gate")\n', "", group("daemon"), False),
    ("HB38 a stale pairing label is taken for a pairing in progress", "HU13", SESSION,
     "        guard !conflict.storage, probe == .held else { return .startFailed }\n",
     "        guard !conflict.storage else { return .startFailed }\n", group("units"), False),
    ("HB39 the settings folder that cannot be searched reads as an empty store", "DN5", "TelegramConcierge/Services/Host/HostContext.swift",
     "        if lstat(url.path, &info) != 0 { return errno == ENOENT ? .absent : .notKnown }\n",
     "        if lstat(url.path, &info) != 0 { return .absent }\n", group("discover"), False),
    ("HB40 a ChatGPT login that cannot be read is \"not signed in\"", "DN1d", STORED,
     "                } catch {\n                    return .notKnown\n                }\n",
     "                } catch {\n                    return .absent\n                }\n", group("discover"), False),
    ("HB41 a paired phone is any record with a name", "DN1b", STORED,
     "        if case .paused = link.currentPhase { return .notKnown }\n", "", group("discover"), False),
    ("HB42 a cancel during the chat check still saves", "TF1", PAIR,
     "        guard !finished, !cancel.isSet else { return }\n        if let failure = check.failure",
     "        guard !finished else { return }\n        if let failure = check.failure", group("telegram-pair"), False),
    ("HB43 the save has no cancellation checkpoint", "TF2", PAIR,
     "            if cancel.isSet { throw CancellationError() }\n", "            _ = cancel\n", group("telegram-pair"), False),
    ("HB44 every failed lease answers running", "TS3", PAIR,
     "            case .unknown(let why): return .storage(why)\n", "            case .unknown: return .running\n", group("telegram-pair"), False),
    ("HB45 the pairing child does not prepare the storage roots", "TS1", PAIR,
     '            do { try StoragePaths.ensureRootsChecked(); return nil } catch { return "\\(error)" }\n', "            return nil\n", group("telegram-pair"), False),
    ("HB46 a probe failure's text carries the token", "TS4", PAIR,
     "            return refuse(\"token_refused\", reason.map { Self.scrub($0, token: raw) })\n",
     "            return refuse(\"token_refused\", reason)\n", group("telegram-pair"), False),
    ("HB47 the page is told Stop succeeded before it is decided", "QA3a", "TelegramConcierge/CLI/Menu/MenuHost.swift",
     "            case .notRecorded: return .notSaved\n",
     "            case .notRecorded: return .stopping\n", group("socket"), False),
    # Round 3.
    ("HB52 the exec does not wait for a connection that is being taken", "DC1", UPGRADE,
     "        ExecDescriptors.holdForExec()\n", "", group("daemon"), False),
    ("HB53 a connection whose close-on-exec flag cannot be set is kept", "CX1", "TelegramConcierge/CLI/AppChatSocketServer.swift",
     "                        close(fd)\n                        return (-1, false)\n",
     "                        return (fd, false)\n", group("socket"), False),
    ("HB54 Sign in with ChatGPT records that cannot be read are \"not signed in\"", "DN1e", STORED,
     "                        configured = try SIWCSelection.configuredOrThrow(SIWCSelection.selectionSnapshot(load: value),\n",
     "                        configured = SIWCSelection.isConfigured(SIWCSelection.selectionSnapshot(load: value),\n", group("discover"), False),
    ("HB55 the keep-awake choice of settings that cannot be read is the default", "KA11", KEEP,
     "            wanted = HostStoredState.notKnown\n", "            wanted = savedChoice()\n", group("keepawake"), True),
    ("HB56 Stop in the page after an accepted hand-over records nothing", "QP4", QUIT,
     "        if accepted, acceptedStop { return .alreadyStopping }\n",
     "        if accepted { return .alreadyStopping }\n", group("quit"), False),
    ("HB57 a restart that gives way starts the shutdown itself", "QA7", QUIT,
     "        parkedForTesting += 1\n", "        parkedForTesting += 1\n        requestShutdown()\n", group("socket"), False),
    ("HB58 the teardown seals while a reply is still on its way", "QO1", QUIT,
     "        while acceptedAt != nil, !(openDeliveries.isEmpty && openSaves.isEmpty && carrying == 0) {\n",
     "        while acceptedAt != nil, carrying != 0 {\n", group("quit"), False),
    ("HB59 the writer's limit after an accepted quit is no longer than a writer's own wait", "QO10", QUIT,
     "    static let writerLimitSeconds: Double = 12\n", "    static let writerLimitSeconds: Double = 8\n", group("quit"), False),
    ("HB60 the update exec at the entry loses the host's launch", "DU1", "TelegramConcierge/CLI/UpgradeBarrier.swift",
     "            HostContext.prepareForReexec()\n            HostExitRecord.write(.reexec)\n",
     "            HostExitRecord.write(.reexec)\n", group("daemon"), False),
    ("HB61 an update exec that fails leaves no refused-start record", "DU2", "TelegramConcierge/CLI/UpgradeBarrier.swift",
     '        HostExitRecord.write(.startFailed, detail: "update exec")\n', "", group("daemon"), False),
    ("HB62 the settings writer takes no last look before its durable phase", "TF4", "TelegramConcierge/Services/Settings/SettingsWriter.swift",
     '            if let why = Self.lastLookBeforeDurable?() { return .refused(why, code: "admission") }\n', "", group("telegram-pair"), False),
    ("HB63 an accepted stop leaves the displaced restart announced", "DR3", QUIT,
     "            if current.reason == .stop { UpgradeService.clearRestartMarker() }\n", "", group("daemon"), False),
    ("HB64 the page's Stop does not wait for its own answer before the shutdown", "QA7", "TelegramConcierge/CLI/Menu/MenuHost.swift",
     "                HostQuit.shared.carryOut(manager: manager, delivery: delivered)\n",
     "                HostQuit.shared.carryOut(manager: manager) {}\n", group("socket"), False),
    ("HB65 a refused attempt asked again is decided afresh", "IF9b", QUIT,
     "            if request.seq == kept.seq { return kept.decision }\n",
     "            if request.seq == kept.seq, kept.decision == .accepted { return kept.decision }\n", group("quit"), False),
    ("HB66 a stop over an accepted hand-over leaves the exit record saying handover", "QP4", QUIT,
     "        HostExitPlan.set(reason: stop ? .stop : .handover, requestID: requestID, intentCounter: counter)\n",
     "        if !HostExitPlan.closing { HostExitPlan.set(reason: stop ? .stop : .handover, requestID: requestID, intentCounter: counter) }\n",
     group("quit"), False),
    # Round 4.
    ("HB67 a signal after an accepted quit starts the shutdown itself", "QA9", QUIT,
     "    func signalJoined() { joinedBySignal = true }\n",
     "    func signalJoined() { joinedBySignal = true; Self.requestShutdown() }\n", group("socket"), False),
    ("HB68 the shutdown is asked for before the running task is stopped", "QA9", QUIT,
     "            self.endDelivery(token)\n            if manager.hostTaskActive, manager.beginSwitchSensitive() {\n",
     "            self.endDelivery(token)\n            Self.requestShutdown()\n            if manager.hostTaskActive, manager.beginSwitchSensitive() {\n",
     group("socket"), False),
    ("HB69 the teardown closes the page's server without waiting for the replies that are owed", "QA11", SESSION,
     "        await HostQuit.shared.seal()\n", "", group("socket"), False),
    ("HB70 a Stop in the page over an accepted stop is not owed its page's answer", "QA3b", "TelegramConcierge/CLI/Menu/MenuHost.swift",
     "                let token = HostQuit.shared.beginDelivery()\n", "                let token = 0\n", group("socket"), False),
    ("HB71 a quit is still decided after the teardown sealed", "QA13", QUIT,
     '        if sealed { return }\n', "", group("socket"), False),
    ("HB72 a Stop in the page is still recorded after the teardown sealed", "QO6", QUIT,
     "        if sealed { return .closing }\n", "", group("quit"), False),
    ("HB73 after an accepted quit the teardown waits for a writer only as long as a signal's shutdown", "QA15", SESSION,
     "        await manager.settleSettingsForShutdown(orUntil: { HostQuit.shared.writerDeadline })\n",
     "        await manager.settleSettingsForShutdown()\n", group("socket"), False),
    ("HB74 a forwarded save's result is not owed to its caller", "QA14", "TelegramConcierge/CLI/AppChatSocketServer.swift",
     "            let owed = HostQuit.shared.beginSave()\n",
     "            let owed = 0\n", group("socket"), False),
    ("HB75 the provider's readiness comes from a second, lenient read of the settings", "DI6b", STORED,
     "            return ProviderProfiles.keysConfigured(profile, value: { nonEmpty(store, $0) }) ? .value(profile) : .absent\n",
     "            return ProviderProfiles.isConfigured(profile) ? .value(profile) : .absent\n", group("discover"), False),
    ("HB76 the model's label comes from a second, lenient read of the settings", "DI6b", STORED,
     "effectiveModel(profile, store).map",
     "effectiveModel(profile, KeychainHelper.loadSnapshot()).map", group("discover"), False),
    ("HB77 a used menu link under the app names the Terminal command", "HU22", "TelegramConcierge/CLI/QuickSetup/QuickSetupCommand.swift",
     "    static var usedLinkPage: Response { usedLinkPage(hostedApp: HostContext.isHosted) }\n",
     "    static var usedLinkPage: Response { usedLinkPage(hostedApp: false) }\n", group("units"), False),
    ("HB78 a start that fails on a lease its holder then left ends instead of taking the lease", "DL8", SESSION,
     "            guard !conflict.storage, probe == .free, round < leaseRetryRounds else {\n",
     "            guard false else {\n", group("daemon-more"), False),
    ("HB79 without a host a lock found free turns the pairing wait into the other instance's message and exit 1", "HU20", SESSION,
     "        if hosted ? reason == .pairingWait : pairingLabel {\n",
     "        if reason == .pairingWait {\n", group("units"), False),
    ("HB80 the app socket's listener is published when its flags could not be set", "HU24", "TelegramConcierge/CLI/AppChatSocketServer.swift",
     "        guard !failListenerFlagsForTesting, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,\n              flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {\n",
     "        _ = fcntl(fd, F_SETFD, FD_CLOEXEC); _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)\n        guard true else {\n", group("units"), False),
    ("HB81 the accepted quit's deadline is moved by a later arrival", "QO13", SESSION,
     "        guard !finished, !absolute else { return }\n        absolute = true\n",
     "        guard !finished else { return }\n        absolute = true\n", group("quit"), False),
    ("HB82 a second acceptance arms the quit's deadline again", "QO9", QUIT,
     "            HostExitPlan.setDeadline(now + Self.cleanupLimitSeconds)\n            Self.deadlineHandler?(now)\n        }\n",
     "            HostExitPlan.setDeadline(now + Self.cleanupLimitSeconds)\n        }\n        Self.deadlineHandler?(acceptedAt ?? 0)\n", group("quit"), False),
    ("HB83 a save that is being written at an accepted quit loses its answer (the writer's wait ends early and its result is not owed)", "DW2", SESSION,
     "        await manager.settleSettingsForShutdown(orUntil: { HostQuit.shared.writerDeadline })\n        await HostQuit.shared.seal()\n",
     "        await manager.settleSettingsForShutdown()\n", group("daemon-more"), False),
    # Round 5.
    ("HB84 a start of its own (a supervised or service daemon, a chat) settles a failed lease as a hosted one", "DL10", SESSION,
     "                switch await Self.settleLeaseFailure(conflict, label: label, hosted: HostContext.isHosted) {\n",
     "                switch await Self.settleLeaseFailure(conflict, label: label, hosted: HostContext.isAdopted) {\n", group("daemon-more"), False),
    ("HB85 without a host a retry that failed ends on what holds the lease then, not on what the start met first", "DL11", SESSION,
     "                if !hosted { return .ended(leaseEnd(original.conflict, pairingLabel: original.pairingLabel, probe: probe, hosted: false)) }\n",
     "                if !hosted { return .ended(leaseEnd(conflict, pairingLabel: pairingLabel, probe: probe, hosted: false)) }\n", group("daemon-more"), False),
    ("HB86 a signal's shutdown without an accepted quit waits for a save's answer (a slow caller turns exit 0 into 130)", "DS3", QUIT,
     "        while acceptedAt != nil, !(openDeliveries.isEmpty && openSaves.isEmpty && carrying == 0) {\n",
     "        while !(openDeliveries.isEmpty && openSaves.isEmpty && carrying == 0) {\n", group("daemon-more"), False),
    ("HB86b the same, seen in the decision step", "QO0", QUIT,
     "        while acceptedAt != nil, !(openDeliveries.isEmpty && openSaves.isEmpty && carrying == 0) {\n",
     "        while !(openDeliveries.isEmpty && openSaves.isEmpty && carrying == 0) {\n", group("quit"), False),
    ("HB87 the kept answer asked again is not owed through its write", "QA16", QUIT,
     "            // first, and nothing is carried out twice.\n            owe(client)\n",
     "            // first, and nothing is carried out twice.\n", group("socket"), False),
    ("HB88 the answer `accepted` to a cancel is not owed through its write", "QA17", QUIT,
     "            if decision == Decision.accepted.decision { owe(client) }\n", "", group("socket"), False),
    ("HB89 a press after the seal over an earlier stop is told it is stopping (with no answer owed any more)", "QO6b", QUIT,
     "        if sealed { return .closing }\n        if accepted, acceptedStop { return .alreadyStopping }\n",
     "        if accepted, acceptedStop { return .alreadyStopping }\n        if sealed { return .closing }\n", group("quit"), False),
    ("HB90 the chat's own exit does not settle an accepted quit", "QA18", QUIT,
     "    func settleBeforeOwnExit() async {\n        await seal()\n    }\n",
     "    func settleBeforeOwnExit() async {\n    }\n", group("socket"), False),
    ("HB99 the chat's own exit admits a quit while it closes", "QA18a", QUIT,
     "    func settleBeforeOwnExit() async {\n        await seal()\n",
     "    func settleBeforeOwnExit() async {\n        guard accepted else { return }\n        await seal()\n", group("socket"), False),
    ("HB91 the chat closes its children, page and socket on its own exit before an accepted quit is settled", "HU26", SESSION,
     "        await HostQuit.shared.settleBeforeOwnExit()\n        Self.shutdownChildProcesses(",
     "        Self.shutdownChildProcesses(", group("units"), False),
    ("HB92 the page's answer to an action is not owed until it is written", "QA12b", "TelegramConcierge/CLI/Menu/MenuHost.swift",
     "        server.owedAnswer = HostQuit.pageAnswers\n", "", group("socket"), False),
    ("HB93 a phone's change of the route is not owed its result", "QA19", "TelegramConcierge/Services/ConversationManager+PhoneRequests.swift",
     "        let owed = request.type == .routeSet ? HostQuit.shared.beginSave() : 0\n",
     "        let owed = 0\n", group("socket"), False),
    ("HB94 the forced end starts at the bound itself (the exit falls past it)", "DW3", QUIT,
     "    static let forceAfterSeconds: Double = cleanupLimitSeconds - forcedCleanupSeconds\n",
     "    static let forceAfterSeconds: Double = gracefulLimitSeconds\n", group("daemon-more"), False),
    ("HB95 the children's cleanup after an accepted quit gets a fresh wait of its own", "QO9b", QUIT,
     "        return min(ordinary, max(0, deadline - ProcessInfo.processInfo.systemUptime))\n",
     "        return ordinary\n", group("quit"), False),
    ("HB96 which ChatGPT sign-in files are read comes from a second, lenient look at the settings", "DN1f", STORED,
     "                let directory = SubscriptionSharing.storeDirectory(stored: store)\n",
     "                let directory = SubscriptionSharing.storeDirectory()\n", group("discover"), False),
    ("HB97 under the app the page's Telegram refusal sends the user to Stop and the Terminal command", "QA20", "TelegramConcierge/CLI/Menu/MenuWorkflow.swift",
     "            if underApp {\n", "            if false {\n", group("socket"), False),
    ("HB98 under the app the security line names the Terminal command", "HU25", "TelegramConcierge/Resources/QuickSetup/menu.js",
     "      ? T('. Details: send /status to Briglia.', '. Dettagli: invia /status a Briglia.')\n",
     "      ? T('. Details: type briglia doctor in a terminal.', '. Dettagli: scrivi briglia doctor in un terminale.')\n", group("units"), False),
    ("HB48 the inherited marker is dropped at a descendant's own restart", "HU10b", CONTEXT,
     "        if isHosted { unsetenv(inheritedKey) }\n", "        unsetenv(inheritedKey)\n", group("units"), False),
    ("HB30 any open pairing state shows as an open code", "HS10", STATUS,
     "        if let link = manager.phoneLink, link.snapshot().pairingOpen, link.openOfferSerial != 0 {\n",
     "        if let link = manager.phoneLink {\n", group("socket"), False),
    # Round 6.
    ("HB100 a host file is written through a link at its path, or through a `host` replaced after it was looked at", "HF1", CONTEXT,
     "        try HostDir.opened(create: true).replace(url.lastPathComponent, with: data)\n",
     "        try ensureDirectory()\n        try PrivateStorage.writeAtomically(data, to: url, mode: 0o600)\n", group("units"), False),
    ("HB101 a `host` that is a link to another folder is opened and used", "HF2", CONTEXT,
     "        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC\n",
     "        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC\n", group("units"), False),
    ("HB102 the intent's lock is opened through a link", "HF3", CONTEXT,
     "        var fd = openat(descriptor, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)\n",
     "        var fd = openat(descriptor, name, O_RDWR | O_CREAT | O_NONBLOCK | O_CLOEXEC, 0o600)\n", group("units"), False),
    ("HB103 the supervisor writes its pid into its lock file", "SV6", SUPERVISOR,
     "        case .acquired(let l): lock = l; return .ok\n",
     '        case .acquired(let l): lock = l; _ = ftruncate(l.fd, 0); _ = "\\(getpid())\\n".withCString { pwrite(l.fd, $0, strlen($0), 0) }; return .ok\n',
     group("supervisor"), False),
    ("HB107 an ordinary Telegram save takes a receipt from a field of the request", "TP17", SETUPAPI,
     "        if let operation = pairingReceipt, TelegramPairSession.validOperation(operation) {\n",
     '        if let operation = pairingReceipt ?? (section["operation"] as? String), TelegramPairSession.validOperation(operation) {\n',
     group("telegram-pair"), False),
    ("HB108 `discover` anywhere in the arguments skips the member entry", "HU28", MEMBER,
     '        case "setup-api" where words == ["setup-api", "discover"]:\n',
     '        case "setup-api" where words.contains("discover"):\n', group("units"), False),
    ("HB109 keep_awake.enabled takes the numbers 0 and 1", "KA12", SETUPAPI,
     "                if BashTools.isJSONBoolean(value), let flag = value as? Bool {\n                    try KeychainHelper.save(key: KeychainHelper.keepAwakeEnabledKey",
     "                if let flag = value as? Bool {\n                    try KeychainHelper.save(key: KeychainHelper.keepAwakeEnabledKey",
     group("keepawake"), False),
    ("HB111 a cancel after the teardown sealed is answered (unowed)", "QA22", QUIT,
     "        if sealed { return }\n", '        if sealed, type == "quit" { return }\n', group("socket"), False),
    ("HB112 a change saved in one tab loses its answer to a hosted Stop in another", "QA24", MENUWF,
     "            if hostedStopTaken, pending.committed, case .revoked? = error as? MenuValidity.Voided {\n",
     "            if hostedStopTaken, pending.committed, false, case .revoked? = error as? MenuValidity.Voided {\n", group("socket"), False),
    ("HB113 a sign-in that depends on the registry is decided while the registry cannot be looked up", "DN1g", STORED,
     "                            case .absent, .notKnown: return .notKnown\n",
     "                            case .absent, .notKnown: configured = several\n", group("discover"), False),
    ("HB114 host_status takes a missing link's empty list for the phones", "DN1h", STATUS,
     "        if let link = manager.phoneLink, link.snapshot().pause != .noKey, let entries = manager.pairedPhoneEntries() {\n",
     "        if let entries = manager.pairedPhoneEntries() {\n", group("socket"), False),
    ("HB115 under the app the setup-mode start line names the Terminal command", "HU30b", READINESS,
     "            ? \"⚠ No AI provider is set up yet: Briglia runs in setup mode. Messages get a short reply saying how to add one (Briglia’s settings, from the Briglia app).\"\n",
     "            ? \"⚠ No AI provider is set up yet: Briglia runs in setup mode. Messages get a short reply saying how to add one (`briglia menu`).\"\n",
     group("units"), False),
    ("HB116 under the app the security line suggests briglia doctor", "HU30b", SECURITY,
     '            parts.append(hosted ? "OS updates: checking… (ask again in a moment)"\n',
     '            parts.append(false ? "OS updates: checking… (ask again in a moment)"\n', group("units"), False),
    ("HB117 under the app the daemon's start line sends the user to briglia setup", "HU30b", SESSION,
     '            ? "⚠ Telegram is not configured — the daemon will listen only on the companion-app socket. Telegram is set up before the Briglia app takes over, or while Briglia is off."\n',
     '            ? "⚠ Telegram is not configured — the daemon will listen only on the companion-app socket. Run `briglia setup` to add Telegram."\n',
     group("units"), False),
    ("HB118 under the app the AI lanes' notice about a damaged server list names briglia doctor", "HU34", "TelegramConcierge/Resources/QuickSetup/menu.js",
     "      a.servers_damaged ? h('div', { class: 'notice bad' }, [hostedApp()\n", "      a.servers_damaged ? h('div', { class: 'notice bad' }, [false\n",
     group("units"), False),
    # Round 7.
    ("HB120 another program with the same words counts as the supervisor", "HU35", SCAN,
     "        guard words.count >= 2, runsOwnProgram || URL(fileURLWithPath: words[0]).lastPathComponent == ownName else { return false }\n",
     "        guard words.count >= 2 else { return false }\n", group("units"), False),
    ("HB121 `daemon` and `--all` anywhere make a supervisor", "HU32", SCAN,
     '        if command == "daemon" { return rest.dropFirst().contains("--all") }\n',
     '        if rest.contains("daemon") { return rest.contains("--all") }\n', group("units"), False),
    ("HB124 a status read looks at the supervisor's lock", "SW4", STORED,
     "        guard let runs = SupervisorScan.supervisorRuns() else { return .notKnown }\n",
     '        let probe = open(AssistantRegistry.Paths.live.root.appendingPathComponent("supervisor.lock").path, O_RDONLY | O_CLOEXEC)\n'
     "        if probe >= 0 { if flock(probe, LOCK_SH | LOCK_NB) == 0 { flock(probe, LOCK_UN) }; close(probe) }\n"
     "        guard let runs = SupervisorScan.supervisorRuns() else { return .notKnown }\n", group("supervisor"), False),
    ("HB125 a process of this program that cannot be read counts as no supervisor", "HU37", SCAN,
     "            guard let words = arguments(pid) else {\n                unknown = true\n                continue\n            }\n",
     "            guard let words = arguments(pid) else {\n                continue\n            }\n", group("units"), False),
    ("HB126 the pairing session's lease follows a link and writes through it", "TP18", PAIR,
     "            pairing.plainFileOnly = true\n", "", group("telegram-pair"), False),
    ("HB127 the pairing session's lease takes a lock file with a second name", "TP18", "TelegramConcierge/CLI/InstanceLock.swift",
     "            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {\n",
     "            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {\n", group("telegram-pair"), False),
    ("HB129 an existing `host` is tightened when it is opened", "HF7", CONTEXT,
     '        guard fd >= 0 else {\n            throw Refused("host is not a plain folder, or cannot be opened (\\(String(cString: strerror(errno)))); left alone")\n        }\n'
     '        if adaCLIVersion.hasSuffix("-dev") { afterOpenForTesting?() }\n',
     '        guard fd >= 0 else {\n            throw Refused("host is not a plain folder, or cannot be opened (\\(String(cString: strerror(errno)))); left alone")\n        }\n'
     '        _ = fchmod(fd, 0o700)\n        if adaCLIVersion.hasSuffix("-dev") { afterOpenForTesting?() }\n', group("units"), False),
    ("HB130 a change other than the pairing session's sets the pairing receipt", "QA25", "TelegramConcierge/Services/Settings/SettingsWriter.swift",
     "            if change.writes[KeychainHelper.telegramPairOperationKey] != nil, !pairingReceiptAuthorized {\n",
     "            if false {\n", group("socket"), False),
    # Round 8.
    ("HB131 the pairing session opens a lock file it refused again to look at it", "TP19", PAIR,
     "                return .storage(failure.description)\n            }\n",
     "            }\n", group("telegram-pair"), False),
    ("HB132 a trampoline's own program stands for its target", "HU35", SCAN,
     "            return isSupervisorInvocation(Array(rest.dropFirst(2)), ownName: ownName)\n",
     "            return isSupervisorInvocation(Array(rest.dropFirst(2)), ownName: ownName, runsOwnProgram: runsOwnProgram)\n",
     group("units"), False),
    ("HB133 the default profile's option hides a supervisor", "HU32", SCAN,
     '        if rest.count >= 2, rest[0] == "--profile", rest[1] == AssistantProfile.defaultName {\n'
     "            rest.removeFirst(2)\n"
     '        } else if rest.first == "--profile=" + AssistantProfile.defaultName {\n'
     "            rest.removeFirst()\n"
     "        }\n", "", group("units"), False),
    ("HB134 a supervisor whose program file was renamed by an update is not seen", "HU37", SCAN,
     "            && (Self.isNameOf(ownName, process.name) || programName(process.pid) == ownName) {\n",
     "            && (programName(process.pid) == ownName) {\n", group("units"), False),
    ("HB135 the status reads the arguments of every process of the user", "HU37", SCAN,
     "        for process in table where process.pid != me\n            && (Self.isNameOf(ownName, process.name) || programName(process.pid) == ownName) {\n",
     "        for process in table where process.pid != me {\n", group("units"), False),
    # Round 8, with the released clean-up: the supervisor survives only by being nobody's child.
    ("HB136 the detach trampoline waits for the supervisor (it stays the supervisor's parent, a child of the assistant)", "SV3", DETACH,
     "        // Not waited for: the program is on its own from here.\n        Foundation.exit(0)\n",
     "        var status: Int32 = 0\n        _ = waitpid(pid, &status, 0)\n        Foundation.exit(0)\n", group("supervisor"), False),
    # Round 9.
    ("HB137 the record is renamed over whatever took its name while it was written", "HF9", CONTEXT,
     "            try validate()\n            try requireAbsentOrPlain(name)\n        } catch {",
     "            try validate()\n        } catch {", group("units"), False),
    ("HB138 the restart record is removed by its name, whichever file has it now", "HF10", "TelegramConcierge/Services/Host/HostExitRecord.swift",
     "        if (try? dir.remove(HostFiles.exit.lastPathComponent, ifStill: identity, contents: data)) == nil {\n",
     "        if (try? dir.remove(HostFiles.exit.lastPathComponent)) == nil, identity.inode >= 0 {\n", group("units"), False),
    ("HB139 the intent is read by its path", "HF11", INTENT,
     "        let dir: HostDir?\n        do { dir = try HostDir.openedIfPresent() } catch { return .notKnown }\n"
     "        guard let dir else { return .absent }\n        return decode(dir.read(HostFiles.intent.lastPathComponent))\n",
     "        return decode(HostFiles.read(HostFiles.intent))\n", group("units"), False),
    ("HB140 a `host` made under a strict umask keeps the umask's mode", "HF12", CONTEXT,
     "                guard fchmodat(root, \"host\", 0o700, 0) == 0 else {\n", "                guard true else {\n", group("units"), False),
    ("HB141 the intent's lock made under a strict umask keeps the umask's mode", "HF13", CONTEXT,
     "        if fd >= 0, fchmod(fd, 0o600) != 0 {\n", "        if fd >= 0, false {\n", group("units"), False),
    ("HB142 a held lock sends the pairing session back to a look at the lock by its path", "TP20", PAIR,
     "                if failure.contended { return .running }\n", "", group("telegram-pair"), False),
    ("HB143 another installation's supervisor counts as this one's", "HU38", SCAN,
     "            if held { return true }\n",
     "            if held || pid > 0 { return true }\n", group("units"), False),
    ("HB144 the forced end is counted from when its task first runs", "QO15", SESSION,
     "        deadline = Task {\n            // Counted from the acceptance, however late this task first runs.\n"
     "            let remaining = due - ProcessInfo.processInfo.systemUptime\n",
     "        let armed = ProcessInfo.processInfo.systemUptime\n        deadline = Task {\n"
     "            // Counted from the acceptance, however late this task first runs.\n"
     "            let remaining = due - armed\n", group("quit"), False),
    # Round 10.
    ("HB145 the restart record is removed although it was rewritten in place", "HF14", CONTEXT,
     "            guard now.identity == identity, data == contents else {\n", "            guard now.identity == identity else {\n",
     group("units"), False),
    ("HB146 the lock file the pairing session makes keeps the umask's mode", "TP21", "TelegramConcierge/CLI/InstanceLock.swift",
     "            guard fchmod(fd, 0o600) == 0 else {\n", "            guard true else {\n", group("telegram-pair"), False),
    ("HB147 another failure of the pairing session's own attempt sends it to a look at the lock by its path", "TP22", PAIR,
     "                return .storage(failure.description)\n            }\n",
     "                if failure.storage { return .storage(failure.description) }\n            }\n", group("telegram-pair"), False),
    # Round 11.
    ("HB148 the restart record's entry is not looked at again after its last read", "HF15", CONTEXT,
     "        guard entry.st_mode & S_IFMT == S_IFREG, FileIdentity(entry) == identity else {\n",
     "        guard entry.st_mode & S_IFMT == S_IFREG else {\n", group("units"), False),
    ("HB149 any open file that is the lock file counts, whatever its name", "HU39", SCAN,
     "        URL(fileURLWithPath: path).lastPathComponent == lockName\n",
     "        !path.isEmpty\n", group("units"), False),
    ("HB119 without the app a provider-loss text is changed", "HU30", READINESS,
     '               : "Restart Briglia to set one up (it starts in setup mode: run `\\(AssistantProfile.commandPrefix) menu`)."\n',
     '               : "Restart Briglia to set one up (it starts in setup mode: open the menu)."\n', group("units"), False),
    # The landing folder and the other folders macOS guards with a privacy prompt.
    ("HB150 the landing folder is made on the startup path again (as in v0.2.75)", "LD1", SESSION,
     "        LandingAccess.shared.start()\n",
     "        LandingZone.bootstrap()\n        LandingAccess.shared.start()\n", group("landing"), False),
    ("HB151 the landing check runs on the caller's thread", "LD1", LANDING,
     "        let thread = Thread { [self] in\n            let outcome = Self.probe(quiet: number > 1)\n            self.finish(number, outcome)\n        }\n"
     '        thread.name = "briglia.landing-check"\n        thread.start()\n',
     "        let outcome = Self.probe(quiet: number > 1)\n        self.finish(number, outcome)\n", group("landing"), False),
    ("HB152 the scratch-disk check walks the landing folder on the main thread (as in v0.2.75)", "LD1", AMBIENT,
     "        guard let root = LandingAccess.shared.measurableScratchRoot,\n"
     "              let measurement = await ScratchDiskMonitor.measureAway(root: root) else { return }\n",
     "        let measurement = ScratchDiskMonitor.measure()\n", group("landing"), False),
    ("HB153 a check that is not back never reads `waiting`", "LD2", LANDING,
     "        guard checkRunning, checkNumber == number, state != .waiting else { lock.unlock(); return }\n",
     "        guard false else { lock.unlock(); return }\n", group("landing"), False),
    ("HB154 an answer that comes after `waiting` is not picked up", "LD8", LANDING,
     "        state = outcome\n",
     "        if previous != .waiting { state = outcome }\n", group("landing"), False),
    ("HB155 a refused or failed folder is not checked again", "LD16", LANDING,
     "        if outcome != .available {\n"
     "            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.retryInterval) { [self] in self.check() }\n"
     "        }\n", "", group("landing"), False),
    ("HB156 /importmind reads the file on the main thread (as in v0.2.75)", "LD6", CONTROL,
     "        let opened = await ProtectedFolders.openForReading(expanded)\n"
     "        if opened == .waiting {\n"
     '            try? await sendText("⏳ macOS is asking whether Briglia may open \\(expanded). Answer its prompt on this computer, then send /importmind \\(expanded) again. Nothing was changed.")\n'
     "            return\n"
     "        }\n"
     "        guard case .opened(let descriptor) = opened,\n"
     "              let fingerprint = await Task.detached(operation: {\n"
     "                  Self.mindArchiveFingerprint(handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))\n"
     "              }).value else {\n",
     "        guard let fingerprint = Self.mindArchiveFingerprint(path: expanded) else {\n", group("landing"), False),
    ("HB157 /exportmind writes to the Desktop without checking it", "LD7", CONTROL,
     "        let (destinationDirectory, destinationNote) = await Self.mindExportDestinationChecked()\n",
     "        let (destinationDirectory, destinationNote): (URL, String?) = (Self.mindExportDestinationDirectory(), nil)\n",
     group("landing"), False),
    ("HB158 EPERM is read as another failure", "LU4", LANDING,
     "        code == EPERM ? .notAllowed : .failed(String(cString: strerror(code)))\n",
     "        .failed(String(cString: strerror(code)))\n", group("landing"), False),
    ("HB159 the system prompt keeps naming the landing folder", "LU7", PREP,
     "clone them with --depth 1 in \\(LandingAccess.shared.scratchReposRoot.path)/.",
     "clone them with --depth 1 in \\(LandingZone.scratchReposRoot.path)/.", group("landing"), False),
    ("HB160 /status says nothing while the folder is not available", "LD4", MODELCMD,
     '        for line in LandingAccess.shared.statusLines() { contextLine += "\\n" + line }\n', "", group("landing"), False),
    ("HB161 host_status leaves the landing folder out", "LD1", STATUS,
     '        out["landing"] = landing.value\n', "", group("landing"), False),
    ("HB162 doctor does not ask the running owner", "LD5", DOCTOR,
     '        if let reply = try? OwnerSocket.request(["type": "host_status"], timeout: 5),\n',
     '        if let reply = Optional([String: Any]()),\n', group("landing"), False),
    ("HB163 the private scratch folder is not made", "LD4", LANDING,
     "                guard errno == ENOENT, (try? PrivateStorage.ensureDirectory(path)) != nil, lstat(path.path, &info) == 0 else { return nil }\n",
     "                guard errno == ENOENT, false, lstat(path.path, &info) == 0 else { return nil }\n", group("landing"), False),
    ("HB164 a second disk check waits on a walk that is held", "LU9", SCRATCH,
     "        guard !walking else { walkLock.unlock(); return nil }\n", "", group("landing"), False),
    ("HB165 a walk that came back late is thrown away", "LU10", SCRATCH,
     "            walkLock.lock(); lateWalk = measurement; walkLock.unlock()\n",
     "            _ = measurement\n", group("landing"), False),
    ("HB166 a link where the fallback goes counts as Briglia's private folder", "LU12", LANDING,
     "            guard lstat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),\n",
     "            guard stat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),\n",
     group("landing"), False),
    ("HB167 the backup is written with the default mode (readable by other accounts in the home folder)", "LD7", MINDEXPORT,
     "        let output = try PrivateStorage.openForAppend(sibling)\n",
     "        FileManager.default.createFile(atPath: sibling.path, contents: nil)\n"
     "        let output = try FileHandle(forWritingTo: sibling)\n", group("landing"), False),
    ("HB168 `scratch` is left out of the sweep under the configuration root too", "LU13", PRIVATESTORAGE,
     "        excludedRootChildren.contains(name) || (isData && excludedDataRootChildren.contains(name))\n",
     "        excludedRootChildren.contains(name) || excludedDataRootChildren.contains(name)\n", group("landing"), False),
    ("HB169 the backup's private folder keeps the access entries its folder passes on (macOS ACL)", "LU14", MINDEXPORT,
     "            && folderInfo.st_mode & 0o077 == 0 && PrivateStorage.clearExtendedACL(fd: folder)\n",
     "            && folderInfo.st_mode & 0o077 == 0 && true\n", group("landing"), True),
    ("HB172 the backup file is made directly in the destination folder (visible before it is private)", "LU14", MINDEXPORT,
     "        let sibling = staging.appendingPathComponent(\"b\")\n",
     "        let sibling = destination.deletingLastPathComponent().appendingPathComponent(\".\\(destination.lastPathComponent).tmp-hb172\")\n",
     group("landing"), False),
    ("HB173 the file inside the private folder repeats the backup name (paths longer than the release's)", "LU15", MINDEXPORT,
     "        let sibling = staging.appendingPathComponent(\"b\")\n",
     "        let sibling = staging.appendingPathComponent(destination.lastPathComponent)\n",
     group("landing"), False),
    ("HB174 a private-folder name already taken is used (its contents then removed)", "LU16", MINDEXPORT,
     "            if mkdir(candidate.path, 0o700) == 0 { made = candidate; break }\n",
     "            if (try? PrivateStorage.ensureDirectory(candidate)) != nil { made = candidate; break }\n", group("landing"), False),
    ("HB170 a fallback folder with group or other bits counts as private", "LU12", LANDING,
     "                  info.st_mode & 0o077 == 0 else { return false }\n",
     "                  true else { return false }\n", group("landing"), True),
    ("HB171 a fallback that could not be established is never tried again while the landing state stays", "LD20", LANDING,
     "            if !ready { retryPreparation() }\n", "", group("landing"), False),
    # 0.2.78, B1 provider operations: the key rule.
    ("HB175 any http address may receive a key", "KR1", SERVERS,
     '        case "http": break\n', '        case "http": return true\n', group("key-rule"), False),
    ("HB176 an IPv4 octet with a leading zero passes", "KR1", SERVERS,
     '                  part.count == 1 || part.first != "0", let value = Int(part), value <= 255 else { return nil }\n',
     '                  let value = Int(part), value <= 255 else { return nil }\n', group("key-rule"), False),
    ("HB177 a redirect to another host is followed with the key", "KR4c", KEYED,
     "              !fromHost.isEmpty, fromHost == toHost else { return false }\n",
     "              !fromHost.isEmpty else { return false }\n", group("key-rule"), False),
    ("HB178 a redirect from https down to http is followed", "KR5a", KEYED,
     '        guard fromScheme == toScheme || (fromScheme == "http" && toScheme == "https") else { return false }\n',
     "        _ = (fromScheme, toScheme)\n", group("key-rule"), False),
    ("HB179 a 303 after a POST is sent on as a POST", "KR5e", KEYED,
     '            if http.statusCode == 303 || ((http.statusCode == 301 || http.statusCode == 302) && method == "POST") {\n',
     "            if false, method.isEmpty {\n", group("key-rule"), False),
    ("HB180 a model listing keeps a name that contains a short key", "KR7e", SETUPAPI,
     "            payload[\"models\"] = models.filter { PhoneKeys.scrubbed($0, key) != nil }\n",
     "            payload[\"models\"] = models.filter { !PhoneKeys.carries($0, key) }\n", group("key-rule"), False),
    ("HB181 a failure excerpt is cut before the key is redacted", "KR7d", WIZARDIO,
     "            let body = String(data: data, encoding: .utf8)\n                .map { redacting(secret, in: $0) }?\n"
     "                .trimmingCharacters(in: .whitespacesAndNewlines)\n                .prefix(140)\n"
     '            let detail = (body?.isEmpty == false) ? " — \\(body!)" : ""\n',
     "            let body = String(data: data, encoding: .utf8)?\n"
     "                .trimmingCharacters(in: .whitespacesAndNewlines)\n                .prefix(140)\n"
     '            let detail = (body?.isEmpty == false) ? " — \\(redacting(secret, in: String(body!)))" : ""\n',
     group("key-rule"), False),
    ("HB182 the OpenAI probe repeats its key", "KR7f", WIZARDIO,
     '        return await expectHTTP200(request, service: "OpenAI", secret: apiKey)\n',
     '        return await expectHTTP200(request, service: "OpenAI")\n', group("key-rule"), False),
    ("HB183 a keyed error answer cut at the limit keeps its excerpt", "KR7g", WIZARDIO,
     "                               cut: data.count >= KeyedHTTP.maxBodyBytes)\n",
     "                               cut: false)\n", group("key-rule"), False),
    ("HB184 the Telegram chat check repeats the token", "KR7h", SETUPAPI,
     "        out.failure = out.failure.map { Probes.redacting(token, in: $0) }\n", "", group("key-rule"), False),
    ("HB185 a Responses probe shows the partial answer", "KR8e", RESPAUX,
     "                let reasonOnly = ResponsesFailure.incomplete(.init(reason: incomplete.reason))\n",
     "                let reasonOnly = ResponsesFailure.incomplete(incomplete)\n", group("key-rule"), False),
    ("HB186 a Responses redirect is reported as a plain failure", "KR8b", SETUPAPI,
     "        case .redirect?:\n            return errorResponse(code: \"insecure_redirect\",\n",
     "        case .redirect?:\n            if !key.isEmpty { return keyedVerdict(\"Responses HTTP 302\", key: key) }\n"
     "            return errorResponse(code: \"insecure_redirect\",\n", group("key-rule"), False),
    ("HB187 browser Verify compares the address with a second read of the store", "KR9d", BROWSER,
     "                       ProviderServers.normalizeBase(base) != savedCustom?.base.flatMap(ProviderServers.normalizeBase) {\n",
     "                       ProviderServers.normalizeBase(base) != ProviderProfiles.configuredEndpoint(.custom).flatMap(ProviderServers.normalizeBase) {\n",
     group("key-rule"), False),
    ("HB188 a saved key is sent to an address other than its own", "KR6c", SETUPAPI,
     "            if server.apiKey != nil, server.baseURL != base {\n",
     "            if server.apiKey == nil, server.baseURL != base {\n", group("key-rule"), False),
    # 0.2.78, B1 provider operations: request ids, waiting changes, status.
    ("HB189 a sign-in action is dispatched before its request id is checked", "PO7e", SETUPAPI,
     "                var request = object\n                // The caller's own request id (Mac app plan H11): validated\n",
     "                if verb == \"subscription\", let action = object[\"action\"] as? String, SIWCSetupAPI.actions.contains(action) {\n"
     "                    respond(await SIWCSetupAPI.perform(object))\n                }\n"
     "                var request = object\n                // The caller's own request id (Mac app plan H11): validated\n",
     group("provider-ops"), False),
    ("HB190 the owner answers the same id with another content as a duplicate", "PO5b", CALLER,
     "                    if recorded != digest { return conflict() }\n", "", group("provider-ops"), False),
    ("HB191 a caller's change goes to the owner as a plain settings_commit", "PO8a", CLIENT,
     '        let requestType = change.requestDigest == nil ? "settings_commit" : "settings_commit_caller"\n',
     '        let requestType = change.requestDigest == nil ? "settings_commit" : "settings_commit"\n', group("provider-ops"), False),
    ("HB192 a lost reply takes another request's recorded outcome", "PO8e", CALLER,
     "        if let recorded = known.digest, recorded != digest { return conflict() }\n", "", group("provider-ops"), False),
    ("HB193 an outcome that cannot be read back is answered from this retry's own fields", "PO8f", PROVOPS,
     "            return callerOutcomeReply(unread, id: id, duplicate: duplicate)\n",
     '            return ["schema": schemaVersion, "ok": true, "request_id": id, "applied": ["identity"]]\n', group("provider-ops"), False),
    ("HB194 ids beyond the 64 full outcomes are forgotten", "PO6e", CALLER,
     "        if records.count > replayWindow { records.removeFirst(records.count - replayWindow) }\n",
     "        if records.count > maxRecords { records.removeFirst(records.count - maxRecords) }\n", group("provider-ops"), False),
    ("HB195 a caller's change is not settled in its own record", "PO9b", PENDING,
     "                records[index].state = r.state\n", "                _ = r.state\n", group("provider-ops"), False),
    ("HB196 a waiting change's digest is read only from the caller record", "PO9a", CALLER,
     "                              since: staged.stagedAt, digest: staged.change.requestDigest ?? record?.digest)\n",
     "                              since: staged.stagedAt, digest: record?.digest)\n", group("provider-ops"), False),
    ("HB197 an offline cancel leaves a gone owner's claim in place", "PO10", PROVOPS,
     "        do { try SettingsRecovery.run() } catch {\n            return .refused(\"The waiting settings changes can't be read (\\(error)).\")\n        }\n",
     "", group("provider-ops"), False),
    ("HB198 the setup default does not say what the provider section must carry", "PO1f", PROVOPS,
     '                "apply_fields": ["preset_host_pin": true]]\n', '                "apply_fields": [String: Any]()]\n', group("provider-ops"), False),
    ("HB199 the capabilities leave request ids out", "PO1a", PROVOPS,
     '            "request_id", "settings_result", "settings_cancel", "settings_pending",\n',
     '            "settings_result", "settings_cancel", "settings_pending",\n', group("provider-ops"), False),
    # 0.2.78 B1 stage 2: the shared verifier, the trust floor's three-way
    # read, the shared placement lock, and the installer's signed-only switch.
    ("HB200 authentication returns a payload whose signature failed", "authenticateEnvelope alone refuses a bad", RVERIFY,
     "        guard ed25519Verify(publicKey: key.publicKey, signature: signature, message: message) else {\n"
     "            throw ReleaseVerifyError.badSignature\n        }\n",
     "        _ = ed25519Verify(publicKey: key.publicKey, signature: signature, message: message)\n", SIGNING, False),
    ("HB201 a trust record that cannot be opened reads as absent", "a file without read permission: unreadable", RVERIFY,
     "            return code == ENOENT ? .absent : .unreadable(String(cString: strerror(code)))\n",
     "            _ = code; return .absent\n", SIGNING, False),
    ("HB202 a trust record that is not a regular file is read as data", "a FIFO in the file's place (never waited on): unreadable", RVERIFY,
     '        guard (info.st_mode & S_IFMT) == S_IFREG else { return .unreadable("not a regular file") }\n', "", SIGNING, False),
    ("HB203 a store replaces a trust record it cannot read", "a FIFO in the file's place (never waited on): unreadable", RVERIFY,
     "            case .unreadable(let why):\n                throw UnreadableError(path: fileURL.path, reason: why)\n",
     "            case .unreadable:\n                state = State(schema: Self.schemaVersion, domains: [:])\n", SIGNING, False),
    ("HB204 the placement lock follows a link", "a link in the lock file's place is refused,", RVERIFY,
     "        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)\n",
     "        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)\n", SIGNING, False),
    ("HB205 the placement lock gives up at once", "two upgrades at once: the one that fails", RVERIFY,
     "            if Date() >= deadline {\n", "            if Date() >= deadline || true {\n", SIGNING, False),
    ("HB206 an upgrade's staged and backup names are shared again", "two upgrades at once: the one that fails", UPGRADE,
     "        let token = UUID().uuidString.prefix(8).lowercased()\n", '        let token = "fixed"\n', SIGNING, False),
    ("HB207 the caller is not asked again once the lock is held", "an authority that ends while the upgrade waits for the lock:", UPGRADE,
     "        // wait for it can outlast the authority that asked (a phone's request).\n        try proceed()\n",
     "        // wait for it can outlast the authority that asked (a phone's request).\n", SIGNING, False),
    ("HB208 the journal swap skips the check under the lock", "journal swap: the check runs once the lock is held,", JOURNAL,
     "        if let refusal = underLock() { throw nothingMoved(refusal) }\n", "", SIGNING, False),
    ("HB209 the journal swap goes ahead when the lock stays busy", "journal swap: the lock busy past the wait", JOURNAL,
     "        do { placement = try UpgradeService.placementLock(in: installDir) } catch {\n            throw nothingMoved(error.localizedDescription, (error as? UpgradeService.UpgradeError)?.placementBusy == true ? .busy : .unwritable)\n        }\n",
     "        placement = (try? UpgradeService.placementLock(in: installDir)) ?? nil\n", SIGNING, False),
    ("HB210 an installed bundle that cannot be read is journaled as absent", "journal swap: an installed bundle that cannot be read", JOURNAL,
     '              old.bundleHash != "absent" || !fm.fileExists(atPath: bundle.path) else {\n', "              true else {\n", SIGNING, False),
    ("HB211 the coordinator reads an unreadable trust floor as no floor", "barrier: an unreadable trust floor", COORD,
     "            if let why = floor.unreadableReason { return UpgradeService.unreadableTrustMessage(why) }\n", "", MA_UPGRADE, False),
    ("HB212 the coordinator does not check again under the lock", "barrier: a newer pair placed while the swap waits", COORD,
     "                                                  underLock: publicationRefusal)\n",
     "                                                  underLock: { nil })\n", MA_UPGRADE, False),
    ("HB213 a cancel raised during the lock wait is not honoured under the lock",
     "a cancel raised while the swap waits for the placement lock is honoured", COORD,
     "                                                  underLock: publicationRefusal)\n",
     '                                                  underLock: { let r = publicationRefusal(); return r?.hasPrefix("cancelled") == true ? nil : r })\n',
     MA_STAGE3, False),
    ("HB214 the update notice applies a manifest over an unreadable trust floor", "R4b", NOTICE,
     "        if let why = trust.unreadableReason {\n"
     '            checkFailed("the release-trust record cannot be read (\\(why)); this check was not applied", offline: false, generation: generation)\n'
     "            return\n        }\n",
     "", NOTICES, False),
    ("HB215 /upgrade accepts a release over an unreadable trust record (both refusals gone)",
     "[integrated] upgrade: an unreadable release-trust record", [
         (UPGRADE, "        if let why = trust.unreadable {\n            return .failed(unreadableTrustMessage(why), reason: .refused(.trust))\n        }\n", ""),
         (UPGRADE, "                } catch let unreadable as ReleaseTrustStore.UnreadableError {\n"
                   "                    // The record became unreadable since it was read: not\n"
                   "                    // known, so this release is not accepted either.\n"
                   "                    return .failed(unreadableTrustMessage(unreadable.reason), reason: .refused(.trust))\n", ""),
     ], None, None, SMOKE_INTEGRATED, False),
    ("HB216 the release fetches are not routed through the CLI's session", "the CLI routes release fetches through its own", RSIGN,
     "extension BoundedHTTP: BoundedHTTPRouting {\n", "extension BoundedHTTP {\n", SIGNING, False),
    ("HB217 BRIGLIA_SIGNED_ONLY=1 falls through to the TLS-only install", "signed-only without a working verifier:", INSTALLER,
     '    if [ "${BRIGLIA_SIGNED_ONLY:-}" = "1" ]; then\n', '    if [ "${BRIGLIA_SIGNED_ONLY:-}" = "on" ]; then\n',
     INSTALLER_E2E, True),
    ("HB218 the installer places on macOS without the shared lock", "placement while another writer holds the shared lock:", INSTALLER,
     '    elif [ "$OS" = "Darwin" ]; then\n        /usr/bin/lockf -k -s -w -t "$LOCK_WAIT" "$DEST_DIR/.briglia-install.lock" \\\n'
     '            /bin/sh -c "$PLACE" sh "$TMP" "$DEST_DIR" "$BUNDLE_NAME" || PLACE_RC=$?\n',
     '    elif [ "$OS" = "Darwin" ]; then\n        /bin/sh -c "$PLACE" sh "$TMP" "$DEST_DIR" "$BUNDLE_NAME" || PLACE_RC=$?\n',
     INSTALLER_E2E, True),
    ("HB219 the installer's probe takes a held lock for a filesystem without locks", "placement while another writer holds the shared lock:",
     INSTALLER, '    if [ "$LOCK_PROBE" != 0 ] && [ "$LOCK_PROBE" != 75 ]; then\n', '    if [ "$LOCK_PROBE" != 0 ]; then\n',
     INSTALLER_E2E, True),
    # 0.2.78 B1 items 5 and 9: setup-api packs.setup, the development sign-in
    # issuer (the Mac app's lab), and the lab pack source.
    ("HB220 packs.setup asks for packs without recording the setup layer", "TU86b", PACKSETUP,
     "        guard (try? PrivateStorage.ensureDirectory(RuntimePaths.dataRoot)) != nil, PythonPack.writeSetupLayerMarker() else {\n",
     "        guard true else {\n", PACKS_SETUP, False),
    ("HB221 packs.setup leaves a missing data folder missing", "TU86", PACKSETUP,
     "        guard (try? PrivateStorage.ensureDirectory(RuntimePaths.dataRoot)) != nil, PythonPack.writeSetupLayerMarker() else {\n",
     "        guard PythonPack.writeSetupLayerMarker() else {\n", PACKS_SETUP, False),
    ("HB222 packs.setup also asks for on-demand packs", "TU86", PACKSETUP,
     '($0.layer == "setup" || $0.layer == "infra")', '($0.layer != "-")', PACKS_SETUP, False),
    ("HB223 a user-must-act outcome loses its cause", "TU89", PACKSETUP,
     '                return ["outcome": "user_must_act", "text": text, "code": report.cause.rawValue]\n',
     '                return ["outcome": "user_must_act", "text": text]\n', PACKS_SETUP, False),
    ("HB224 packs.setup writes no progress", "TU86", PACKSETUP,
     '                FileHandle.standardError.write(Data((line + "\\n").utf8))\n', "                _ = line\n", PACKS_SETUP, False),
    ("HB225 packs.setup takes fields", "TU88", SETUPAPI,
     "            guard data.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) })\n",
     "            guard true || data.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) })\n", PACKS_SETUP, False),
    ("HB226 the capabilities leave packs.setup out", "PO1a", PROVOPS,
     '"openrouter_setup_default", "packs_setup",', '"openrouter_setup_default",', group("provider-ops"), False),
    ("HB227 an invalid development issuer lets requests through", "DI9", SIWCAUTH,
     "        if SIWCDevIssuer.state() == .invalid { throw SIWCError(.local, SIWCDevIssuer.refusal) }\n", "", DEV_ISSUER, False),
    ("HB228 sign-in starts under an invalid development issuer", "DI9", SIWCSIGNIN,
     "        if SIWCDevIssuer.state() == .invalid { throw SIWCError(.local, SIWCDevIssuer.refusal) }\n", "", DEV_ISSUER, False),
    ("HB229 a release version honours the development issuer", "DI4", DEVISSUER,
     '        guard version.hasSuffix("-dev"), let raw = environment[variable] else { return .unset }\n',
     "        guard let raw = environment[variable] else { return .unset }\n", DEV_ISSUER, False),
    ("HB230 a development issuer off loopback is accepted", "DI3", DEVISSUER,
     '["127.0.0.1", "::1", "[::1]"].contains(host), (1...65535).contains(port),', "(1...65535).contains(port),", DEV_ISSUER, False),
    ("HB231 the discovered endpoints may leave the development issuer", "DI6", SIWCAUTH,
     '            guard url.scheme == "http", url.host == host, url.port == port else { return false }\n',
     '            guard url.scheme == "http" else { return false }\n', DEV_ISSUER, False),
    ("HB232 the sign-in endpoints stay on the production issuer", "DI5", SIWCENDPOINT,
     "    static var issuer: String { SIWCDevIssuer.base ?? productionIssuer }\n", "    static var issuer: String { productionIssuer }\n",
     DEV_ISSUER, False),
    ("HB233 the refused browser line shows the sign-in address's query", "DI7", DEVISSUER,
     "        c.query = nil\n", "", DEV_ISSUER, False),
    ("HB234 tokens carried over from another origin are sent to the development issuer", "DI12", SIWCSIGNIN,
     "            send = Set(tombstone.issuerTokens).intersection(send)\n", "", DEV_ISSUER, False),
    ("HB235 retirement credits every held token to the development issuer", "DI12b", SIWCLOGIN,
     "\n                let issued = held.filter { $0.issuer == SIWCEndpoint.issuer }.map(\\.refresh)\n",
     "\n                let issued = held.map(\\.refresh)\n", DEV_ISSUER, False),
    ("HB236 the token parser records no issuer", "DI13", SIWCSIGNIN,
     "earliestRefreshAt: earliest, issuer: SIWCDevIssuer.base)", "earliestRefreshAt: earliest)", DEV_ISSUER, False),
    ("HB237 another origin's token is refreshed at the development issuer", "DI14", SIWCREFRESH,
     "            if SIWCDevIssuer.state() != .unset, old.issuer != SIWCEndpoint.issuer {\n"
     "                throw SIWCError(.signInRequired, SIWCError.signInMessage)\n            }\n", "", DEV_ISSUER, False),
    ("HB238 __pack-lab takes a base with user information", "TU92", PACKLAB,
     "(1...65535).contains(port), c.user == nil, c.password == nil,", "(1...65535).contains(port),", PACKS_SETUP, False),
    ("HB239 __pack-lab writes into a folder that is not empty", "TU92", PACKLAB,
     '        if fm.fileExists(atPath: root.path), !((try? fm.contentsOfDirectory(atPath: root.path)) ?? ["?"]).isEmpty {\n',
     "        if false {\n", PACKS_SETUP, False),
    ("HB240 the lab's infra pack gets the wrong layer", "TU91", PACKLAB,
     '("lab-infra", "infra", "Lab infra pack")', '("lab-infra", "onDemand", "Lab infra pack")', PACKS_SETUP, False),
    ("HB241 setup runs an Apple shim without developer tools", "DT1", "TelegramConcierge/Services/ToolPacks/PackCLT.swift",
     "        return developerTool(name, probe)\n", "        return path\n", group("developer-tools"), True),

    # The lock beside the program where the user may not write (`sudo`).
    ("HB242 whoever may not write beside the program is refused", "PL5", SOLO,
     "        if let name = foreignPlacement(in: dir) { return lock(name, LOCK_SH, in: dir) }\n", "", group("units"), False),
    ("HB243 there, a held lock file sends readers to the folder", "PL6", SOLO,
     "        if let name = foreignPlacement(in: dir) { return lock(name, LOCK_SH, in: dir) }\n",
     "        if let name = foreignPlacement(in: dir) {\n            let result = lock(name, LOCK_SH, in: dir)\n"
     "            if case .busy = result { return lock(\".\", LOCK_SH, in: dir) }\n            return result\n        }\n", group("units"), False),
    ("HB244 a missing lock file sends every reader to the folder", "PL1", SOLO,
     "guard faccessat(dir.descriptor, \".\", W_OK, 0) != 0, rights.contains(errno) else { return nil }\n",
     "guard faccessat(dir.descriptor, \".\", F_OK, 0) == 0 else { return nil }\n", group("units"), False),
    ("HB245 a reader does not notice that the program's folder was replaced", "PL4", SOLO,
     "        return dir.stillNamed() && fstat(fd, &held) == 0\n", "        return fstat(fd, &held) == 0\n", group("units"), False),
    ("HB246 there, a pipe nobody can open counts as an unreadable lock file", "PL8", SOLO,
     "            && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 ? \".\" : nil\n", "            ? \".\" : nil\n", group("units"), False),

    # 0.2.82 X2: activity as observed over the host socket.
    ("X82-A1 a main turn never increments turns_started", "HA3", STATUS,
     "            if working { started += 1 }\n", "", group("socket"), False),
    ("X82-A2 a main turn counts twice", "HA3", STATUS,
     "            if working { started += 1 }\n", "            if working { started += 2 }\n", group("socket"), False),
    ("X82-A3 releasing the run leaves activity working", "HA4", "TelegramConcierge/Services/ConversationManager.swift",
     "            hostActivity.setWorking(activeRunId != nil && runMode != .setup)\n",
     "            if activeRunId != nil && runMode != .setup { hostActivity.setWorking(true) }\n", group("socket"), False),
    ("X82-A4 idle keeps the working span's timestamp", "HA4", STATUS,
     "            since = Int(Date().timeIntervalSince1970)\n",
     "            if working { since = Int(Date().timeIntervalSince1970) }\n", group("socket"), False),
    ("X82-A5 a mid-turn progress message ends the working span", "HA3a", [
        ("TelegramConcierge/Services/ConversationManager.swift",
         "    private(set) var hostActivity = HostStatus.Activity()\n", "    var hostActivity = HostStatus.Activity()\n"),
        ("TelegramConcierge/Services/ConversationManager+Channels.swift",
         "        let target = lastMidTurnUserAddress ?? address\n",
         "        hostActivity.setWorking(false)\n        let target = lastMidTurnUserAddress ?? address\n"),
    ], None, None, group("socket"), False),
    ("X82-A6 a setup exchange counts as a main turn", "HA1", [
        ("TelegramConcierge/Services/ConversationManager.swift",
         "    private(set) var hostActivity = HostStatus.Activity()\n", "    var hostActivity = HostStatus.Activity()\n"),
        ("TelegramConcierge/Services/ConversationManager+SetupMode.swift",
         "    func answerSetupExchange(to userMessage: Message) {\n",
         "    func answerSetupExchange(to userMessage: Message) {\n"
         "        hostActivity.setWorking(true)\n        defer { hostActivity.setWorking(false) }\n"),
    ], None, None, group("socket"), False),
    ("X82-A7 a turn waits inline for an unrelated parked retry", "HA11", "TelegramConcierge/Services/ConversationManager+Channels.swift",
     "                    Task { await flushParkedOutbound() }\n",
     "                    await flushParkedOutbound()\n", group("socket"), False),
    ("X82-A8 the turn finishes without waiting for its final Telegram send", "HA10", "TelegramConcierge/Services/ConversationManager+MidTurn.swift",
     "                        try await sendText(finalResponse, to: replyTo)\n",
     "                        if replyTo.kind == .telegram {\n                            _ = Task { try? await self.sendText(finalResponse, to: replyTo) }\n                        } else {\n                            try await sendText(finalResponse, to: replyTo)\n                        }\n", group("socket"), False),
    ("X82-A9 the turn finishes without waiting for its queued document", "HA12", "TelegramConcierge/Services/ConversationManager+MidTurn.swift",
     "                        try await self?.sendDocument(data, filename: filename, caption: caption, mimeType: mimeType, to: replyTo)\n",
     "                        _ = Task { @MainActor [weak self] in\n"
     "                            try? await self?.sendDocument(data, filename: filename, caption: caption, mimeType: mimeType, to: replyTo)\n"
     "                        }\n", group("socket"), False),
    ("X82-A10 turns_finished is a JSON boolean instead of an integer", "HS1a", STATUS,
     '"turns_finished": started - (working ? 1 : 0)', '"turns_finished": started > (working ? 1 : 0)', group("socket"), False),

    # 0.2.84 unified updates. HostCheckLog omits the detail separator for
    # bare labels. Leave the last word for break_matcher's trailing space.
    ("U84-01 replay acknowledges a visible primary admission without confirming its flush",
     "uncertain admission remains uncertain on replay and", "TelegramConcierge/Services/UpgradeIntentStore.swift",
     "                return try files.confirm(original, id: id)\n",
     "                if original.id == id { return Admission(intent: original) }\n"
     "                return try files.confirm(original, id: id)\n", "__upgrade-intent-selftest", False),
    ("U84-02 a join saves its alias but loses the steps excluded from that request",
     "lost join replies preserve per-alias exclusions for the same", "TelegramConcierge/Services/UpgradeIntent.swift",
     "        exclusions?[id] = excluded\n", "        exclusions?[id] = []\n", "__upgrade-intent-selftest", False),
    ("U84-03 a changed artifact URL leaves the displayed selection token valid",
     "url rejects old", "TelegramConcierge/Services/UpgradeObservation.swift",
     r'ReleaseSecurity.digest(Data("\($0.size)|\($0.sha256)|\($0.url)".utf8))',
     r'ReleaseSecurity.digest(Data("\($0.size)|\($0.sha256)".utf8))', "__upgrade-intent-selftest", False),
    ("U89-01 a failed update check waits for its ordinary turn", "service: tried again after 5, 15 and 60 min", NOTICE,
     "            UpdateNotice.checkFailed(&s, problem, offline: offline, now: now)\n",
     "            s.lastCheckProblem = problem\n            s.lastCheckOffline = offline\n", NOTICES, False),
    ("U89-02 a check without an answer hides the offer", "an offer survives a check without an answer",
     "TelegramConcierge/Services/UpgradeObservation.swift",
     '$0.failure != "offline" && $0.checkedAt > good', '$0.checkedAt > good', "__upgrade-intent-selftest", False),
    ("U89-03 a refused answer leaves the offer standing", "a refused answer takes the offer back",
     "TelegramConcierge/Services/UpgradeObservation.swift",
     '$0.failure != "offline" && $0.checkedAt > good', '$0.failure == "never" && $0.checkedAt > good', "__upgrade-intent-selftest", False),
    ("U89-04 a kept offer is installed without another check", "an offer kept that way is checked again",
     "TelegramConcierge/Services/UpgradeObservation.swift",
     'check == "ok" && failedAt == nil && checkedAt <= now', 'check == "ok" && checkedAt <= now', "__upgrade-intent-selftest", False),
    ("U89-05 a failed Check now leaves the next check hours away", "after a failed Check now the automatic check comes",
     "TelegramConcierge/Services/UpgradeObservation.swift",
     "        checkSoonAfterFailure(result)\n", "", "__upgrade-intent-selftest", False),
    ("U89-11 a refused release is offered again without a connection", "a refused answer counts until a good one comes",
     "TelegramConcierge/Services/UpgradeObservation.swift",
     '!failures.contains(where: { $0.failure != "offline" && $0.checkedAt > good.checkedAt })', 'failed.failure == "offline"',
     "__upgrade-intent-selftest", False),
    ("U89-12 a release refused by Check now stays with the automatic check", "a release refused by Check now is not offered again",
     "TelegramConcierge/Services/UpgradeObservation.swift",
     " else { s.upgradeObservation = result }", "", "__upgrade-intent-selftest", False),
    ("U89-13 a refused answer leaves what the automatic check had found", "service: a refused answer takes the place of what was found",
     "TelegramConcierge/Services/UpdateNoticeEngine.swift",
     "        if !offline { s.upgradeObservation = ", "        if false { s.upgradeObservation = ", NOTICES, False),
    ("U89-06 the page opened by the app asks for Terminal's access",
     "opened by the app: Terminal's access does not count", "TelegramConcierge/CLI/Menu/MenuWorkflow.swift",
     "            if env.appAccess() ?? env.quick.fullDiskAccessGranted() {",
     "            if env.quick.fullDiskAccessGranted() {", "__menu-selftest", False),
    ("U89-07 Briglia can be started in the Terminal window the app opened",
     "opened by the app: no start in this Terminal window", "TelegramConcierge/CLI/Menu/MenuWorkflow.swift",
     "            if what == \"start\", offInApp {",
     "            if what == \"start\", offInApp, what.isEmpty {", "__menu-selftest", False),
    ("U89-08 Telegram is required on the app's page",
     "opened by the app: Telegram is optional", "TelegramConcierge/CLI/Menu/MenuWorkflow.swift",
     "        case .telegram: return !snapshot.underApp\n",
     "        case .telegram: return true\n", "__menu-selftest", False),
    ("U89-14 the name is required on the app's page",
     "opened by the app: the name is optional", "TelegramConcierge/CLI/Menu/MenuWorkflow.swift",
     "        case .name: return !snapshot.underApp\n",
     "        case .name: return true\n", "__menu-selftest", False),
    ("U89-15 the OpenAI key is required on the app's page",
     "opened by the app: the OpenAI key is optional", "TelegramConcierge/CLI/Menu/MenuWorkflow.swift",
     "        case .openai: return openAIRequired && !snapshot.underApp\n",
     "        case .openai: return openAIRequired\n", "__menu-selftest", False),
    ("U89-09 a record of the app that cannot be read counts as no record",
     "the app's record: full, less, none, damaged, missing", "TelegramConcierge/CLI/Menu/MenuAppAccess.swift",
     "        guard fd >= 0 else { return false }\n",
     "        guard fd >= 0 else { return nil }\n", "__menu-selftest", False),
    ("U89-10 less access counts as full",
     "the app's record: full, less, none, damaged, missing", "TelegramConcierge/CLI/Menu/MenuAppAccess.swift",
     "return record[\"permissionsPassed\"] as? String == \"full\"",
     "return record[\"permissionsPassed\"] is String", "__menu-selftest", False),
    ("U84-04 phone authority trusts the saved switch epoch after revocation",
     "revocation after decision skips all later text", "TelegramConcierge/Services/UpgradeAuthority.swift",
     "            let current = PhoneGrantEpoch.read()\n", "            let current = recorded\n",
     "__phone-channel-selftest --only manager-exec-progress-revoked", False),
    ("U84-05 an indeterminate phone wipe preserves the old upgrade generation",
     "WM10a indeterminate phone commit invalidates update grants despite the abort", [
         ("TelegramConcierge/Services/UpgradeIntentWipe.swift",
          "                case .refused:\n                    pending.phoneCommit = .refused\n",
          "                case .refused, .notKnown:\n                    pending.phoneCommit = .refused\n"),
         ("TelegramConcierge/Services/UpgradeIntentWipe.swift",
          "                case .done, .notKnown:\n", "                case .done:\n"),
     ], None, None, "__phone-channel-selftest --only manager-wipe", False),
    ("U84-06 cancelling the waiting CLI also cancels an already authorized app exchange",
     "late cancellation and unrelated transaction leave authorized step", "TelegramConcierge/Services/UpgradeAppStep.swift",
     "        if transactionID == nil { endApp(.cancelled, code, detail: detail, now: now) }\n",
     "        endApp(.cancelled, code, detail: detail, now: now)\n", "__upgrade-intent-selftest", False),
    ("U84-07 app ingress between polls no longer resets the 120-second free span",
     "work entirely between polls resets 120 s; read-only queries leave it", "TelegramConcierge/Services/ConversationManager.swift",
     "    var browserSettingsAppIngress = 0 { didSet { UpgradeWork.shared.changed() } }\n",
     "    var browserSettingsAppIngress = 0\n", "__upgrade-intent-selftest", False),
    ("U84-08 a failed free recheck leaves a staged step accepted instead of waiting",
     "busy return preserves authenticated", "TelegramConcierge/Services/ConversationManager+UpgradeExecution.swift",
     '                if ownsUpgradeWork { try end("busy_return") }\n',
     '                if ownsUpgradeWork && upgradeStaging == nil { try end("busy_return") }\n',
     "__upgrade-intent-selftest", False),
    ("U84-09 solo placement leaves the committed intent in installing at restart",
     "manager-exec-progress-solo committed before restart", COORD,
     "        try? settings.publication?.placed()\n",
     "        if !settings.solo { try? settings.publication?.placed() }\n",
     "__phone-channel-selftest --only manager-exec-progress-solo", False),
    ("U84-10 recovery requires a closed barrier even for a verified committed pair",
     "XE2b one restart and one final notice to the requesting phone, no repeated command result",
     "TelegramConcierge/Services/UpgradeRecovery.swift",
     "guard pair == evidence.pair, barrier.state != .stuck,",
     "guard pair == evidence.pair, barrier.state == .closed,",
     "__phone-channel-selftest --only manager-exec-upgrade", False),
    ("U84-11 a paused Telegram status command is retained again after its reply",
     "handover drains ordered backlog with control consumed", "TelegramConcierge/Services/ConversationManager+UpgradeBarrier.swift",
     "            await inTelegramReplyScope { _ = await self.handleControlCommandIfNeeded(line) }\n",
     "            await inTelegramReplyScope { _ = await self.handleControlCommandIfNeeded(line) }\n"
     "            if Self.upgradeExempt(line) { keep.append(update) }\n", "__upgrade-intent-selftest", False),
    ("U84-12 the signed parent cannot establish management until its first update check",
     "signed starter authenticates over a live parent", H + "HostUpdates.swift",
     'return View(kind: report.updater == "ok" ? "managed" : "host_unreported",',
     'return View(kind: report.updater == "ok" && report.app.check != "none" ? "managed" : "host_unreported",',
     group("socket"), True),
    ("U84-13 a receipt can omit its nullable transaction field",
     "missing transaction is not a null", H + "HostUpdateRequests.swift",
     'guard step["txn"] != nil, step["outcome"] is String,', 'guard step["outcome"] is String,',
     "__upgrade-intent-selftest", False),
    ("U84-14 a negative integer generation masks invalid receipt grammar",
     "receipt grammar before -1 refused before management or intent", H + "HostUpdateRequests.swift",
     "let g = Int(n.stringValue), report || g >= 0", "let g = Int(n.stringValue), g >= 0",
     "__upgrade-intent-selftest", False),
    ("U84-15 completion under a replacement adoption releases the dependent CLI",
     "first replacement evidence never", "TelegramConcierge/Services/UpgradeAppStep.swift",
     "                    if !sameAdoption, appFirst == true, cli?.state == .waiting {\n"
     "                        abandoned = true\n"
     '                        finish(.failed, code: "prerequisite_failed", now: now)\n'
     "                    }\n", "", "__upgrade-intent-selftest", False),
    ("U84-16 leaving under a changed adoption cancels without retiring the old claim",
     "staleLeaving retires claim then", "TelegramConcierge/Services/UpgradeAppStep.swift",
     "        if !sameAdoption && transactionID == nil {\n            releaseApp(at: i, now: now)\n",
     '        if !sameAdoption && transactionID == nil {\n            if report.updater != "leaving" { releaseApp(at: i, now: now) }\n',
     "__upgrade-intent-selftest", False),
    ("U84-17 a legacy reservation replays before the first authenticated heartbeat",
     "legacyAuthorization authorization busy", "TelegramConcierge/Services/UpgradeAppStep.swift",
     "            guard host.report != nil else { return .busy }\n",
     "            guard host.report != nil || adoptionID == nil else { return .busy }\n",
     "__upgrade-intent-selftest", False),
    # Attempt 2 takes the 'visible only' branch on the original.
    ("U84-18 a repeated terminal receipt is acknowledged without confirming durability",
     "uncertain receipt 2 not", H + "HostUpdateRequests.swift",
     "                    _ = try files.confirm(current, id: current.id)\n", "", "__upgrade-intent-selftest", False),
    ("U84-24 a ready update hides that it waits for the other assistants",
     "a ready update says that it waits for the other assistants", "TelegramConcierge/Services/UpgradeStatus.swift",
     'let waiting = othersBusy && record.cli?.state == .accepted ? "free" : record.waitingFor',
     "let waiting = record.waitingFor", "__upgrade-intent-selftest", False),
    ("U84-19 the last recipient check lets update text reach a UI-capable phone",
     "manager-exec-progress-solo no update chat to UI", H + "HostNotices.swift",
     "        guard !device.updatesUI else { return .absent }\n",
     "",
     "__phone-channel-selftest --only manager-exec-progress-solo", False),
    ("U84-20 a solo download sends the coordinated pause warning to the old phone",
     "manager-exec-progress-solo only download at staging", "TelegramConcierge/Services/ConversationManager+UpgradeExecution.swift",
     "sendPhoneCLIProgress(solo ? download : download + pause, for: expected)",
     "sendPhoneCLIProgress(download + pause, for: expected)",
     "__phone-channel-selftest --only manager-exec-progress-solo", False),
    ("U84-21 a proven outbox non-write permanently consumes the restart delivery",
     "unwritten durable result dispositions", "TelegramConcierge/Services/UpgradeResults.swift",
     "        case .refused(.filesNotKnown), .refused(.storage): return nil\n",
     "        case .refused(.filesNotKnown): return nil\n", "__phone-channel-selftest --only manager-update-recovery", False),
    ("U84-22 the handover drain reopens admission during accepted shutdown",
     "drained handover keeps admission", QUIT,
     "            if !accepted && manager.upgradeParkedFor == nil { manager.resumeAdmission() }\n",
     "            if accepted { manager.admissionPaused = false }\n"
     "            else if manager.upgradeParkedFor == nil { manager.resumeAdmission() }\n", group("socket"), False),
    ("QS84-01 discarded Go inference replaces the only runtime key with an absent profile key", "RP85 mixed-false",
     "TelegramConcierge/CLI/RoutePicker.swift",
     '!= OpenCodeGo.baseURL {\n                store = base\n',
     '!= OpenCodeGo.baseURL {\n                store = base\n'
     '                store[KeychainHelper.openAICompatibleApiKeyKey] = base[ProviderProfiles.opencodeApiKeyKey]\n',
     group("route-picker"), False),
    ("QS84-02 a different path on the Go host counts as the same endpoint", "RP87 path",
     "TelegramConcierge/CLI/RoutePicker.swift",
     "a.port == b.port && a.percentEncodedPath.utf8.elementsEqual(b.percentEncodedPath.utf8)",
     "a.port == b.port", group("route-picker"), False),
    ("QS84-03 canonically equivalent key strings count as identical bytes", "RP87 bytes",
     "TelegramConcierge/CLI/RoutePicker.swift",
     "value?.utf8.elementsEqual(slot.utf8) == true", "value == slot", group("route-picker"), False),
    ("QS84-04 a bound carrier can replace a different saved server key", "RP91",
     "TelegramConcierge/CLI/RoutePicker.swift",
     '$0.apiKey?.utf8.elementsEqual((old.apiKey ?? "").utf8) == true', "$0.keyed", group("route-picker"), False),
    ("QS84-05 a queued ChatGPT switch ignores rotation of the outgoing key's only backup", "RP89 chatgpt",
     "TelegramConcierge/CLI/RoutePicker.swift",
     "provider != Profile.openrouter.rawValue, let key = current.backingKey",
     "provider != Profile.openrouter.rawValue, provider != Profile.chatgpt.rawValue, let key = current.backingKey",
     group("route-picker"), False),
    ("QS84-06 the owner rejects a safely backed official switch without an explicit outgoing profile", "RP82",
     "TelegramConcierge/Services/Settings/SettingsWriter.swift",
     "guard SIWCSettingsOp.reactivation(stored: SIWCSelection.withSharedOffer(current)) == op else {",
     "guard current[ProviderProfiles.activeProfileKey] != nil, SIWCSettingsOp.reactivation(stored: SIWCSelection.withSharedOffer(current)) == op else {",
     group("route-picker"), False),
    ("QS84-07 a keyless switch leaves a redundant custom key in the runtime slot", "RP90 mirrored=true",
     "TelegramConcierge/CLI/RoutePicker.swift",
     "if !server.keyed, current.backingKey == ProviderProfiles.customApiKeyKey,",
     "if !server.keyed, base[ProviderServers.customBindingKey] != nil, current.backingKey == ProviderProfiles.customApiKeyKey,",
     group("route-picker"), False),
    ("QS84-08 moving a named server leaves the picker basis unchanged", "RP5",
     "TelegramConcierge/CLI/RoutePicker.swift",
     'routing[row.id] = ["endpoint": server.baseURL, "keyed": server.keyed',
     'routing[row.id] = ["keyed": server.keyed', group("route-picker"), False),
    ("QS84-09 the picker reports the remembered model as running", "RP43 opencode",
     "TelegramConcierge/CLI/RoutePicker.swift",
     '"model": model, "effort": effort, "models":', '"model": profileModel, "effort": effort, "models":',
     group("route-picker"), False),
    ("QS84-10 inactive Go advertises raw effort instead of the effective level", "RP38 inactive gpt-5.6-luna",
     "TelegramConcierge/CLI/RoutePicker.swift",
     '"effort": effort, "models": models.map', '"effort": profileEffort ?? effort, "models": models.map',
     group("route-status"), False),
    ("QS84-11 editing the running Go effort also overwrites a different model's saved effort",
     "RP80 effort-only edit preserves divergent model slots", "TelegramConcierge/CLI/RoutePicker.swift",
     "if savedModel {", "if savedModel || provider == Profile.opencode.rawValue {", group("route-status"), False),
    ("QS84-12 the official route stays eligible during a pending sign-in", "RP54 official",
     "TelegramConcierge/Services/Settings/SettingsWriter+SIWC.swift",
     "let file = try? store.readTokens(), file.pendingLogin == nil,",
     "let file = try? store.readTokens(),", group("route-picker"), False),
    ("QS84-13 changing OpenRouter effort also changes the inactive Go profile", "RP12",
     "TelegramConcierge/CLI/RoutePicker.swift",
     "[KeychainHelper.openRouterReasoningEffortKey: level]",
     "[KeychainHelper.openRouterReasoningEffortKey: level, ProviderProfiles.opencodeReasoningEffortKey: level]",
     group("route-picker"), False),
    ("QS84-14 a saved OpenRouter key alone no longer offers the implicit model", "RP32b",
     "TelegramConcierge/CLI/RoutePicker.swift",
     "        var model = savedModel\n",
     "        if profile == .openrouter, id != active, stored[KeychainHelper.openRouterModelKey] == nil { return nil }\n"
     "        var model = savedModel\n", group("route-status"), False),
    ("QS84-15 expired selector IDs stay pinned beyond the replay window", "RP64b",
     "TelegramConcierge/Services/Settings/SettingsCallerRequests.swift",
     "return admission.closed() != true", "return admission.closed() != nil", group("route-status"), False),
    ("QS84-16 recovery reports an interrupted unjournaled write as refused", "RP70 interrupted after settings write",
     "TelegramConcierge/Services/Settings/SettingsCallerRequests.swift",
     "records[index].state = \"uncertain\"\n                records[index].message = \"Briglia stopped before recording", "records[index].state = records[index].timedSelector == true ? \"refused\" : \"uncertain\"\n                records[index].message = \"Briglia stopped before recording",
     group("route-status"), False),
    ("QS88-01 a leftover of the old ChatGPT login hides the other providers", "RP93 never opencode",
     "TelegramConcierge/CLI/RoutePicker.swift", "result.backingKey == nil, !holdsOldLogin(original) {",
     "result.backingKey == nil {", group("route-picker"), False),
    ("QS88-02 an unsaved key at any address counts as the old ChatGPT login", "RP83 mixed",
     "TelegramConcierge/CLI/RoutePicker.swift", "SubscriptionEndpoint.inference) else { return false }",
     "SubscriptionEndpoint.inference) else { return true }", group("route-picker"), False),
    ("QS88-03 an additional assistant is not offered the shared ChatGPT account", "RP96 fresh",
     "TelegramConcierge/CLI/RoutePicker.swift", "let offer = SIWCSelection.sharedOffer(settings)",
     "let offer: [String: String?]? = nil", group("route-picker"), False),
    ("QS88-04 choosing another provider also saves a ChatGPT choice", "RP97 fresh",
     "TelegramConcierge/CLI/RoutePicker.swift", "if provider == Profile.chatgpt.rawValue, let offer = current.offer {",
     "if let offer = current.offer {", group("route-picker"), False),
    ("QS88-05 an assistant with an account of its own is offered another one", "RP100 own",
     "TelegramConcierge/Services/SIWC/SIWCSelection.swift",
     "SubscriptionSharing.scope(stored: stored) == .shared, stored[ChatGPTRoute.routeKey] == nil,",
     "stored[ChatGPTRoute.routeKey] == nil,", group("route-picker"), False),
    ("QS88-06 the owner refuses the shared account that the list offered", "RP98 fresh",
     "TelegramConcierge/Services/Settings/SettingsWriter.swift",
     "guard SIWCSettingsOp.reactivation(stored: SIWCSelection.withSharedOffer(current)) == op else {",
     "guard SIWCSettingsOp.reactivation(stored: current) == op else {", group("route-picker"), False),
    ("QS90-01 the status does not name who runs a model", "RPH1",
     "TelegramConcierge/CLI/RoutePicker.swift", "if !hosts.isEmpty { out[\"hosts\"] = hosts.mapValues(RoutePicker.hostFields) }",
     "_ = hosts", group("route-picker"), False),
    ("QS90-02 the list of companies asks about a model that is not offered", "RPH3",
     "TelegramConcierge/CLI/RoutePicker.swift", "        guard current.hosts[model] != nil else { throw invalid }\n        let endpoints",
     "        let endpoints", group("route-picker"), False),
    ("QS90-03 a chosen company is ignored", "RPH4",
     "TelegramConcierge/CLI/RoutePicker.swift", "if let host = choice[\"host\"] {",
     "if let host = choice[\"host\"], host.isEmpty {", group("route-picker"), False),
    ("QS90-04 automatic keeps the company", "RPH5",
     [("TelegramConcierge/CLI/PickerService+Selection.swift", "            choice = .automatic\n", "            choice = nil\n"),
      ("TelegramConcierge/CLI/PickerService+Selection.swift", "guard (OpenRouterPinMap.effectivePin(after, model: destination) ?? []) == required,\n              try routerModel(destination, after, tables: tables).host == host else {",
       "guard try routerModel(destination, after, tables: tables).host != nil else {")],
     "", "", group("route-picker"), False),
    ("QS90-05 a company that does not run the model is saved", "RPH8",
     [("TelegramConcierge/CLI/PickerService+Selection.swift", "guard rows.contains(where: { $0.slug == slug }) else { throw Refusal(.unavailable) }\n", ""),
      ("TelegramConcierge/CLI/PickerService+Selection.swift", "guard case .served = Pin.validate(pin: pin, endpoints: endpoints) else { throw Refusal(.unavailable) }", "_ = pin")],
     "", "", group("route-picker"), False),
    ("QS90-06 a fifth field that is no host is accepted", "RP6 invalid shape or tuple 0",
     "TelegramConcierge/CLI/RoutePicker.swift", 'choice.count == 4 || (choice.count == 5 && choice["host"] != nil),',
     "choice.count >= 4,", group("route-picker"), False),
    ("QS90-07 a company name that repeats a saved key is shown", "RPH13",
     [("TelegramConcierge/CLI/PickerService+Selection.swift", "                  !CredentialCatalog.looksLikeCredential(row.name, store: store) else { throw Refusal(.unavailable) }",
       "                  !row.name.isEmpty else { throw Refusal(.unavailable) }"),
      ("TelegramConcierge/CLI/RoutePicker.swift", """joined(separator: "\\n"), store: stored)\n        else { throw unlisted }""",
       """joined(separator: "\\n"), store: [:])\n        else { throw unlisted }""")],
     "", "", group("route-picker"), False),
    ("QS90-08 a saved model with no company of its own is looked up", "RPH15",
     "TelegramConcierge/CLI/RoutePicker.swift", "            guard current.hosts[model] != nil else { throw invalid }\n",
     "", group("route-picker"), False),
    ("AU90-01 an update nobody asked for joins one that is under way", "automatic: never beside another",
     "TelegramConcierge/Services/UpgradeIntentStore.swift", "turn == nil || view.active != nil || wanted.pending",
     "turn == nil || wanted.pending", "__upgrade-intent-selftest", False),
    ("AU90-02 a person who asks joins it instead of getting their own", "automatic: a person who asks before it began",
     "TelegramConcierge/Services/UpgradeIntentStore.swift", "current.automatic == true, !current.decided, !current.began {",
     "current.automatic == true, !current.decided, current.id.isEmpty {", "__upgrade-intent-selftest", False),
    ("AU90-03 the app takes back what a person asked for", "automatic: the app can't take a person's update back",
     "TelegramConcierge/Services/UpgradeIntentStore.swift", "if record.cancellable, !automatic || record.automatic == true {",
     "if record.cancellable {", "__upgrade-intent-selftest", False),
    ("AU90-04 the wait isn't looked at when it is asked for", "automatic: refused before the wait is",
     "TelegramConcierge/Services/UpgradeIntentStore.swift", "|| (wanted.cli != nil && check.automaticAt.map { $0 <= now } != true)",
     "", "__upgrade-intent-selftest", False),
    ("AU90-05 a version that was put back is tried again from here", "automatic: rolled_back ends it,",
     "TelegramConcierge/Services/UpgradePublication.swift", "if automatic == true, rollback {",
     "if automatic == true, rollback, id.isEmpty {", "__upgrade-intent-selftest", False),
    ("AU90-06 it begins hours later", "automatic: begins after longer:",
     "TelegramConcierge/Services/UpgradePublication.swift", "guard !automaticOver(Self.automaticStart, now: now), supervised(host)",
     "guard supervised(host)", "__upgrade-intent-selftest", False),
    ("AU90-07 the app's part waits without an end", "the app's part an hour later: over",
     "TelegramConcierge/Services/UpgradeAppStep.swift", "if transactionID == nil, automaticOver(Self.automaticApp, now: now) {",
     "if transactionID == nil, automaticOver(.max / 2, now: now) {", "__upgrade-intent-selftest", False),
    ("AU90-08 the window is opened again and again all night", "a window that ends three times before the exchange: over",
     "TelegramConcierge/Services/UpgradeAppStep.swift", "else if steps[index].stepGen > Self.automaticClaims {",
     "else if steps[index].stepGen > .max / 2 {", "__upgrade-intent-selftest", False),
    ("AU90-09 one that began nothing is news on the phone", "automatic: one that began nothing is no news",
     "TelegramConcierge/Services/UpgradeStatus.swift", "$0.automatic != true || $0.began",
     "$0.id != \"\" || $0.began", "__upgrade-intent-selftest", False),
    ("AU90-10 a clock that was slow at the first look shortens the wait", "a version seen before it was signed",
     "TelegramConcierge/Services/UpgradeObservation.swift",
     "return max(published + waitHours * 3600, max(published, firstSeen) + UpgradeService.shortestWait * 3600)",
     "return firstSeen + waitHours * 3600", "__upgrade-intent-selftest", False),
    ("AU90-11 a look from the future is believed", "a check from the future doesn't count",
     "TelegramConcierge/Services/UpgradeObservation.swift", " && $0.checkedAt <= now + 300 }",
     " }", "__upgrade-intent-selftest", False),
    ("AU90-12 it doesn't say that nobody asked", "automatic: accepted once the wait is over,",
     "TelegramConcierge/Services/UpgradeStatus.swift", "if record.automatic == true { out[\"automatic\"] = true }",
     "", "__upgrade-intent-selftest", False),
    ("AU90-13 a version that was withdrawn is still announced", "a withdrawn version is not",
     "TelegramConcierge/Services/UpdateNoticeEngine.swift", "s.domain(env.domain)?.lowerSince == nil,",
     "", "__update-notice-selftest --only observation", False),
    ("AU90-14 it goes on without the Mac app that started it", 'automatic: it ends when the Mac app is',
     'TelegramConcierge/Services/UpgradePublication.swift', 'now: now), supervised(host) else { notStarted(now)',
     'now: now) else { notStarted(now)', "__upgrade-intent-selftest", False),
    ("AU90-15 another process of Briglia goes on with it", 'automatic: it ends when another process',
     'TelegramConcierge/Services/UpgradeIntent.swift', 'startedIn == .current && view.managed',
     'view.managed', "__upgrade-intent-selftest", False),
    ("AU90-16 0.2.89 goes on with it as if a person had asked", "0.2.89 doesn't go on with it: waiting",
     'TelegramConcierge/Services/UpgradeIntent.swift', '        grants = [Grant(authority: .app, steps: [])]\n',
     '', "__upgrade-intent-selftest", False),
    ("AU90-17 it starts beside an update from a terminal", 'automatic: refused while an update from a terminal',
     'TelegramConcierge/Services/UpgradeIntentStore.swift', 'if automatic, turn == nil || view.active != nil',
     'if automatic, view.active != nil', "__upgrade-intent-selftest", False),
    ("AU90-18 the engine doesn't say that the app took it back", 'automatic: the app takes back what it started,',
     'TelegramConcierge/Services/UpgradeIntentStore.swift', 'detail: automatic ? "taken_back" : nil, now: now',
     'detail: nil, now: now', "__upgrade-intent-selftest", False),
    ("AU90-19 a clock that is ahead shortens the wait", 'a clock that is always a day',
     'TelegramConcierge/Services/UpgradeObservation.swift', 'automaticFrom.flatMap { from in clockAhead.map { from + $0 } }',
     'automaticFrom', "__upgrade-intent-selftest", False),
    ("AU90-20 the first look counts by this computer's clock", "a slow clock doesn't shorten the wait,",
     'TelegramConcierge/Services/UpgradeObservation.swift', 'result.firstSeen = max(served, now)',
     'result.firstSeen = now', "__upgrade-intent-selftest", False),
    ("AU90-21 a lost connection is forgotten when somebody begins to work", 'automatic, engine: a lost connection ends it, also',
     'TelegramConcierge/Services/ConversationManager+UpgradeExecution.swift', '            guard expected.automatic == true else {\n                if try await checkpoint()',
     '            guard expected.automatic == true, expected.id.isEmpty else {\n                if try await checkpoint()', "__upgrade-intent-selftest", False),
    ("AU90-22 one that was interrupted is taken up again", 'automatic, engine: interrupted while checking,',
     'TelegramConcierge/Services/ConversationManager+UpgradeExecution.swift', 'if expected.automatic == true { try drop() } else { try end("busy_return") }',
     'try end("busy_return")', "__upgrade-intent-selftest", False),
    ("AU90-23 the server's clock isn't asked again before the download", 'automatic, engine: a clock that jumped ahead',
     'TelegramConcierge/Services/ConversationManager+UpgradeExecution.swift', '        if expected.automatic == true,\n           observation.seen',
     '        if expected.automatic == true, expected.id.isEmpty,\n           observation.seen', "__upgrade-intent-selftest", False),
    ("AU90-24 something else unfinished is told as put back", 'automatic, engine: something else unfinished',
     'TelegramConcierge/Services/ConversationManager+UpgradeExecution.swift', '} else if reason == .recovery, expected.automatic == true {',
     '} else if reason == .recovery, expected.id.isEmpty {', "__upgrade-intent-selftest", False),
    ("AU90-25 somebody's own check doesn't silence a version that is gone", '/upgrade check finds 133:',
     'TelegramConcierge/Services/UpdateNoticeEngine.swift', '            if d.lowerSince == nil { d.lowerSince = now }\n            if let sequence { d.lastLowerSequence = sequence }',
     '            if let sequence { d.lastLowerSequence = sequence }', "__update-notice-selftest --only observation", False),
    ("AU90-26 a version that is gone is still called available", '4a',
     'TelegramConcierge/Services/UpdateNoticeText.swift', 'o.sequence > installed, record?.lowerSince != nil {',
     'o.sequence > installed, record?.lowerSince != nil, o.version.isEmpty {', "__update-notice-selftest --only observation", False),
    ("AU90-27 a person who asks for one part takes over both", 'automatic: while its engine is being put in, a person who asks for the engine only',
     'TelegramConcierge/Services/UpgradeIntent.swift', 'if !included.isEmpty, open.allSatisfy(included.contains) { automatic = nil }',
     'if !included.isEmpty { automatic = nil }', "__upgrade-intent-selftest", False),
    ("AU90-28 a leave is forgotten once the app reports again", 'automatic: the Mac app is being left',
     'TelegramConcierge/Services/Host/HostUpdateRequests.swift', 'if current.endForeign(report, now: now) { try files.save(current) }',
     '', "__upgrade-intent-selftest", False),
    ("AU90-29 another setup of the Mac app takes it over", 'automatic: another setup of the Mac app reports',
     'TelegramConcierge/Services/UpgradeIntent.swift', 'report.updater == "leaving" || report.adoption_id != startedFor ||',
     'report.updater == "leaving" ||', "__upgrade-intent-selftest", False),
    ("AU90-30 the engine's part begins for another setup of the Mac app", 'automatic: it ends when another setup',
     'TelegramConcierge/Services/UpgradeIntent.swift', 'view.managed && startedFor != nil && view.report?.adoption_id == startedFor',
     'view.managed', "__upgrade-intent-selftest", False),
    ("AU90-31 the server's word alone says when a version was first seen", "a server's time that is hours old",
     'TelegramConcierge/Services/UpgradeObservation.swift', 'result.firstSeen = max(served, now)',
     'result.firstSeen = served', "__upgrade-intent-selftest", False),
    ("AU90-32 a look without the server's time counts", "a look without the server's time",
     'TelegramConcierge/Services/UpgradeObservation.swift', 'if let served = manifest.servedAt.map({ Int($0.timeIntervalSince1970) }) {',
     'if let served = manifest.servedAt.map({ Int($0.timeIntervalSince1970) }) ?? Optional(now) {', "__upgrade-intent-selftest", False),
    ("AU90-33 an answer is forgotten when somebody begins to work", 'automatic, engine: an older one is offered by now while',
     'TelegramConcierge/Services/ConversationManager+UpgradeExecution.swift', 'else { try await failed("superseded"); return }',
     'else { if try await checkpoint() { try end("superseded") }; return }', "__upgrade-intent-selftest", False),
    ("AU90-34 a damaged download is tested again when somebody begins to work", 'automatic, engine: a download that fails its test while',
     'TelegramConcierge/Services/ConversationManager+UpgradeExecution.swift', 'guard let accepted else { try await failed("manifest_invalid"); return }',
     'guard let accepted else { if try await checkpoint() { try end("manifest_invalid") }; return }', "__upgrade-intent-selftest", False),
    ("AU90-35 a person is told the name of the update theirs replaced", 'automatic: a disk that fails before',
     'TelegramConcierge/Services/UpgradeIntentStore.swift', '                files.forgetSaved()\n',
     '', "__upgrade-intent-selftest", False),
    ("AU90-36 anybody here takes one back in the app's name", 'automatic: only the Mac app takes one back',
     'TelegramConcierge/Services/Host/HostUpdateRequests.swift', '|| fromApp || object["automatic"] != nil {',
     '|| fromApp {', "__upgrade-intent-selftest", False),
    ("AU90-37 an interruption before anything was moved is told as put back", 'interrupted at prepared',
     'TelegramConcierge/Services/UpgradeRecovery.swift', 'barrier.rolledBack == pair && barrier.untouched != true ? "rollback"',
     'barrier.rolledBack == pair ? "rollback"', "__upgrade-intent-selftest", False),
    ("AU90-38 the first look of a person's update doesn't silence a version that is gone",
     'an update a person asked for finds its version withdrawn at',
     'TelegramConcierge/Services/UpgradeObservation.swift', '        uncommittedUpgradeCheck = nil\n        tellNotices(result)\n',
     '        uncommittedUpgradeCheck = nil\n', "__upgrade-intent-selftest", False),
    ("AU90-39 the look before the download doesn't silence a version that is gone",
     'an update a person asked for finds its version withdrawn just',
     'TelegramConcierge/Services/ConversationManager+UpgradeExecution.swift', '        tellNotices(observation)\n',
     '', "__upgrade-intent-selftest", False),
    ("AU90-40 the engine follows by itself in another process than the one that took it", 'the app first: once it is in, the engine',
     'TelegramConcierge/Services/UpgradeAppStep.swift', '            else if automatic == true { notStarted(now) }\n',
     '', "__upgrade-intent-selftest", False),
    ("AU90-41 somebody hears that they joined an update that has nothing of theirs", 'automatic: what a person hears then',
     'TelegramConcierge/Services/ConversationManager+UpgradeIntent.swift', 'nothing ? "Another update is already running. " : ',
     '', "__upgrade-intent-selftest", False),
    ("AU90-42 somebody is told to repair what was put back", 'nobody is told to repair',
     'TelegramConcierge/Services/ConversationManager+UpgradeIntent.swift', 'let result = steps.first?.publicOutcome',
     'let result = steps.first?.outcome', "__upgrade-intent-selftest", False),
    ('AU90-43 an exchange that came to nothing is followed by another after a leave', 'automatic: the Mac app is being left: an exchange that was allowed already',
     'TelegramConcierge/Services/UpgradeAppStep.swift', '        if startedFor == nil { endApp(.failed, "not_started", now: now) }\n        // Its window ended again and again before the exchange. Nobody is there to see it.\n        else if',
     '        // Its window ended again and again before the exchange. Nobody is there to see it.\n        if', '__upgrade-intent-selftest', False),
    ("AU90-44 the app's part begins in another process than the one that took it", 'automatic: in another process (the app alone)',
     'TelegramConcierge/Services/UpgradeIntent.swift', '{ startedIn != .current && !decided && cli?.state != .done }',
     '{ false }', '__upgrade-intent-selftest', False),
    ("AU90-45 the app doesn't follow the engine that was replaced for it", 'automatic: in another process (the app, its engine is in)',
     'TelegramConcierge/Services/UpgradeIntent.swift', '{ startedIn != .current && !decided && cli?.state != .done }',
     '{ startedIn != .current && !decided }', '__upgrade-intent-selftest', False),
    ('AU90-46 a failure is forgotten because its time ran out meanwhile', 'automatic, engine: a lost connection after its time',
     'TelegramConcierge/Services/ConversationManager+UpgradeExecution.swift', 'current.automatic == true, !current.decided else { return }',
     'current.automatic == true, current.authorize(now: at) else { return }', '__upgrade-intent-selftest', False),
    ('AU90-47 a failure is forgotten because the store is busy', 'automatic, engine: a failure is kept until it can be',
     'TelegramConcierge/Services/ConversationManager+UpgradeExecution.swift', '} catch UpgradeRefusal.busy { try await Task.sleep(nanoseconds: 250_000_000) }\n            }',
     '} catch UpgradeRefusal.busy { return }\n            }', '__upgrade-intent-selftest', False),
    ("AU90-48 a first file that couldn't be moved is told as put back", "automatic, engine: when the first file can't be moved,",
     'TelegramConcierge/CLI/UpgradeJournal.swift', '(j.phase == .prepared || j.nextStep == "binary-aside")',
     'j.phase == .prepared', '__upgrade-intent-selftest', False),
    ('AU90-49 the Mac app is told a later time because this clock is ahead', 'automatic: a clock that is a day ahead',
     'TelegramConcierge/Services/UpgradeStatus.swift', 'observation.automaticFrom',
     'observation.automaticAt', '__upgrade-intent-selftest', False),
    ("AU90-50 one that is refused after an old look isn't followed by a new look", 'automatic: refused after a look from two hours ago,',
     'TelegramConcierge/Services/Host/HostUpdateRequests.swift', '                lookAgainIfOld(store, now: now)\n',
     '', '__upgrade-intent-selftest', False),
    ('AU90-51 an older answer recommends a withdrawn version again', "an older answer doesn't take back",
     'TelegramConcierge/Services/UpdateNoticeEngine.swift', ', d.lowerSince.map({ $0 <= now }) == true { d.lowerSince = nil }',
     ' { d.lowerSince = nil }', '__update-notice-selftest --only observation', False),
    ('AU90-52 asked again, somebody hears that they joined an update that has nothing of theirs', 'automatic: …and they hear the same',
     'TelegramConcierge/Services/UpgradeIntentStore.swift', 'nothing: record.joinedNothing?.contains(id) == true)',
     'nothing: false)', '__upgrade-intent-selftest', False),
    ("AU90-53 it begins without the Mac app's word", "automatic, engine: without the Mac app's word",
     "TelegramConcierge/Services/ConversationManager+UpgradeExecution.swift", "expected.automatic != true || HostUpdates.shared.permitted(expected.id)",
     "true", "__upgrade-intent-selftest", False),
    ("AU90-54 the Mac app's word lasts for hours", "automatic: that word lasts seconds, and is for this",
     "TelegramConcierge/Services/Host/HostUpdates.swift", "return instant - permission.at <= Self.permissionLasts",
     "return instant - permission.at <= .seconds(7200)", "__upgrade-intent-selftest", False),
    ("AU90-64 taking an update counts as the Mac app's word again", "automatic: taken doesn't mean that it may begin, also when asked",
     "TelegramConcierge/Services/Host/HostUpdateRequests.swift",
     "            // Taking an automatic one isn't the Mac app's word that it may begin: somebody may have come back since it asked.\n",
     "            if automatic { store.hostUpdates.permit(result.intent.id) }\n", "__upgrade-intent-selftest", False),
    ("AU90-55 anybody on this Mac may say that it may begin", "automatic: only by the Mac app, for this one",
     "TelegramConcierge/Services/Host/HostUpdateRequests.swift", 'type == "upgrade_permit" || fromApp', "fromApp", "__upgrade-intent-selftest", False),
    ("AU90-56 the app is replaced while an assistant works", "automatic: while an assistant works the app isn't replaced;",
     "TelegramConcierge/Services/Host/HostUpdateRequests.swift", "guard record.automatic == true else { return try allow(now) }",
     "guard record.automatic == true, work != nil else { return try allow(now) }",
     "__upgrade-intent-selftest", False),
    ("AU90-57 one that nobody asked for is taken while an assistant works", "automatic: while an assistant works it isn't taken,",
     "TelegramConcierge/Services/Host/HostUpdateRequests.swift", "guard work != nil else { throw UpgradeRefusal.busy }", "",
     "__upgrade-intent-selftest", False),
    ("AU90-58 a version that was put back is started by itself again", "automatic: this version was put back here before:",
     "TelegramConcierge/Services/UpgradeIntentStore.swift", "let refusal = UpgradeBarrier.automaticRefusal(cli.sequence) { throw refusal }",
     "let refusal = UpgradeBarrier.automaticRefusal(cli.sequence), refusal != .putBack { throw refusal }", "__upgrade-intent-selftest", False),
    ("AU90-59 nobody remembers that a person's update was put back", "a person's update that doesn't start is put back, and that is",
     [("TelegramConcierge/CLI/UpgradeJournal.swift", "try UpgradeBarrier.noting(staged.version, staged.sequence, paths) {",
       "try ({ try $0() } as (() throws -> Void) throws -> Void) {"),
      ("TelegramConcierge/CLI/UpgradeJournal.swift", '                if !untouched { try? UpgradeBarrier.wasPutBack(j.newVersion, j.newSequence, paths) }\n', "")],
     None, None, "__upgrade-intent-selftest", False),
    ("AU90-60 a stop before the first file counts as put back", "automatic, engine: …and it may try that version on another",
     "TelegramConcierge/CLI/UpgradeBarrier.swift", "            case .absent: tookIn(sequence, paths)\n",
     "            case .absent: break\n", "__upgrade-intent-selftest", False),
    ("AU90-61 a version counts as put back although it is installed by now", "interrupted at installed",
     "TelegramConcierge/CLI/UpgradeJournal.swift", "        UpgradeBarrier.tookIn(j.newSequence, paths)\n",
     "", "__upgrade-intent-selftest", False),
    ("AU90-62 nobody remembers that `briglia upgrade` put a version back", "rollback after both placements: remembered whenever something was",
     "TelegramConcierge/CLI/UpgradeService.swift", "throws { try UpgradeBarrier.noting(update.version, update.sequence, firstMove: move) }",
     "throws { try move() }", "__upgrade-intent-selftest", False),
    ("AU90-63 it starts although nobody can tell what was put back", "automatic: refused while nobody can tell what was put",
     "TelegramConcierge/CLI/UpgradeBarrier.swift", "        case .malformed: return .busy\n",
     "        case .malformed: return nil\n", "__upgrade-intent-selftest", False),
    ("AU90-65 it is noted only when it is put back, and an interruption before that loses it", "interrupted at noted-binary-aside",
     "TelegramConcierge/CLI/UpgradeJournal.swift", "try UpgradeBarrier.noting(staged.version, staged.sequence, paths) {",
     "try ({ try $0() } as (() throws -> Void) throws -> Void) {", "__upgrade-intent-selftest", False),
    ("AU90-66 a rollback that can't be noted again isn't finished", "automatic, engine: if it can't be noted while it is put back it",
     "TelegramConcierge/CLI/UpgradeJournal.swift", "                if !untouched { try? UpgradeBarrier.wasPutBack(j.newVersion, j.newSequence, paths) }\n",
     "                guard untouched || (try? UpgradeBarrier.wasPutBack(j.newVersion, j.newSequence, paths)) != nil else { return .stuck(\"could not record rollback\") }\n",
     "__upgrade-intent-selftest", False),
    ("AU90-67 files are moved although it can't be noted", "automatic, engine: if it can't be noted before the first file is",
     "TelegramConcierge/CLI/UpgradeBarrier.swift", "            try wasPutBack(version, sequence, paths)\n",
     "            try? wasPutBack(version, sequence, paths)\n", "__upgrade-intent-selftest", False),
    ("AU90-68 the last step doesn't ask for the word again", "automatic, engine: the word is too old when it finally gets its turn:",
     "TelegramConcierge/Services/UpgradePublication.swift", "guard HostUpdates.shared.permitted(id), !record.automaticOver(",
     "guard !record.automaticOver(", "__upgrade-intent-selftest", False),
    ("AU90-69 the last step doesn't look at the time again", "automatic, engine: its 15 minutes are over when it finally gets its turn:",
     "TelegramConcierge/Services/UpgradePublication.swift", "guard HostUpdates.shared.permitted(id), !record.automaticOver(UpgradeIntent.automaticStart, now: clock()) else { return false }",
     "guard HostUpdates.shared.permitted(id) else { return false }", "__upgrade-intent-selftest", False),
    ("AU90-70 somebody who begins after the look doesn't keep the app from being replaced", "automatic: an assistant that begins after the look keeps the app",
     "TelegramConcierge/Services/Host/HostUpdateRequests.swift", "try UpgradeWork.shared.withFree { $0 == work ? try allow(clock?() ?? now) : .busy }",
     "try work.map { _ in try allow(clock?() ?? now) }", "__upgrade-intent-selftest", False),
    ("AU90-71 another assistant says that nothing runs without having looked", "a command that outlives its turn isn't on the tile, and no",
     "TelegramConcierge/Services/ConversationManager+UpgradeBarrier.swift", "guard let work = UpgradeWork.shared.free, await upgradeBusyReason(initiating: true, free: true) == nil,\n              UpgradeWork.shared.free == work else { return directoryActivity",
     "guard let work = UpgradeWork.shared.free else { return directoryActivity", "__stage4-selftest --only directory-observations", False),
    ("AU90-72 the tile decides whether another assistant is free", "a command that outlives its turn isn't on the tile, and no",
     "TelegramConcierge/CLI/HostDisplayActivity.swift", "DirectoryActivity.extra($0, executable: $1, quietAt: work)",
     "DirectoryActivity.extra($0, executable: $1)", "__stage4-selftest --only directory-observations", False),
    ("AU90-73 an update that moved nothing is told as put back", "terminal journal first rename",
     "TelegramConcierge/CLI/UpgradeCoordinator.swift", "ordinary: barrier.rolledBack == nil || barrier.untouched == true ? nil : .rolledBack",
     "ordinary: barrier.rolledBack == nil ? nil : .rolledBack", "__upgrade-intent-selftest", False),
    ("AU90-74 it counts as in place for good before the update is closed", "automatic, engine: put back only after it had been recorded, and",
     "TelegramConcierge/CLI/UpgradeJournal.swift", "        try UpgradeBarrier.writeFile(installed, to: paths.installed)\n        killPoint(\"installed\")\n",
     "        try UpgradeBarrier.writeFile(installed, to: paths.installed)\n        UpgradeBarrier.tookIn(j.newSequence, paths)\n        killPoint(\"installed\")\n",
     "__upgrade-intent-selftest", False),
    ("AU90-75 interrupted right after it was closed, it counts as put back for good", "interrupted at closing",
     [("TelegramConcierge/CLI/UpgradeJournal.swift", "        UpgradeBarrier.tookIn(j.newSequence, paths)\n", ""),
      ("TelegramConcierge/CLI/UpgradeCoordinator.swift", "        UpgradeJournal.cleanup(settings.paths)\n        UpgradeJournal.killPoint(\"closed\")\n",
       "        UpgradeJournal.cleanup(settings.paths)\n        UpgradeBarrier.tookIn(barrier.targetSequence, settings.paths)\n        UpgradeJournal.killPoint(\"closed\")\n")],
     None, None, "__upgrade-intent-selftest", False),
    ("AU90-76 an older version that is put back makes it forget the newer one", "automatic, engine: an older version is put back after a newer",
     "TelegramConcierge/CLI/UpgradeBarrier.swift", "        if case .value(let last) = readFile(paths.putBack, as: PutBack.self), last.sequence > sequence { return }\n",
     "", "__upgrade-intent-selftest", False),
    ("AU90-77 only the newest version that was put back is remembered", "automatic, engine: an older version is put back after a newer",
     "TelegramConcierge/CLI/UpgradeBarrier.swift", "last.sequence >= sequence ? .putBack : nil", "last.sequence == sequence ? .putBack : nil",
     "__upgrade-intent-selftest", False),
    ("AU90-78 the last step of the app's part doesn't look at the time again", "automatic: the app's hour is over before it is decided: it isn't",
     "TelegramConcierge/Services/Host/HostUpdateRequests.swift", "$0 == work ? try allow(clock?() ?? now) : .busy", "$0 == work ? try allow(now) : .busy",
     "__upgrade-intent-selftest", False),
    ("AU90-79 what another assistant can't take back at once it never takes back", "what an assistant said of itself and can't take back at first",
     "TelegramConcierge/Services/DirectoryActivity.swift", "        // Until what it said before is gone, each look tries again to take it back.\n",
     "        quiet = nil\n", "__stage4-selftest --only directory-observations", False),
    ("AU90-80 after a reinstall it still counts as put back", "interrupted at repair-closed",
     [("TelegramConcierge/CLI/UpgradeJournal.swift", "        UpgradeBarrier.tookIn(receipt.sequence, paths)\n", ""),
      ("TelegramConcierge/Services/UpgradeRecovery.swift", "        UpgradeBarrier.tookIn(sequence, paths)\n", "")],
     None, None, "__upgrade-intent-selftest", False),
    ("AU90-81 the time GitHub's cache has kept the answer counts twice", "the time GitHub's cache has kept the answer isn't added to it",
     "TelegramConcierge/CLI/ReleaseVerify.swift", "        return date\n    }\n\n    /// Streams an artifact to `file`",
     "        return date.addingTimeInterval(answer?.value(forHTTPHeaderField: \"Age\").flatMap(TimeInterval.init) ?? 0)\n    }\n\n    /// Streams an artifact to `file`",
     "__upgrade-intent-selftest", False),
    ("AU90-82 an assistant that looks at the clock makes the others busy", "automatic: an assistant that looks at the clock doesn't make",
     "TelegramConcierge/Services/UpgradePublication.swift", "UpgradeFiles.take(machine, shared: true)", "UpgradeFiles.take(machine)",
     "__upgrade-intent-selftest", False),
    ("QS90-09 a saved key in a model's name goes out to OpenRouter", 'RPH16',
     'TelegramConcierge/CLI/RoutePicker.swift', '                guard PickerService.safe(model.id, store: stored) else { continue }\n',
     '', group("route-picker"), False),
]


def run(cmd, cwd, timeout=None, env=None):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)


def edits_of(entry):
    """[(file, old, new), ...]: one edit, or the list a break gives in place of its file."""
    _, _, rel, old, new, _, _ = entry
    return list(rel) if isinstance(rel, list) else [(rel, old, new)]


def unindented(output):
    """The output with every line's leading spaces removed (indented suites)."""
    return "\n".join(line.lstrip(" ") for line in output.splitlines())


IN_PLACE = False


def build(tree, scratch):
    if IN_PLACE:
        # The repository's own build (the build system its ordinary builds use).
        r = run(["swift", "build", "-j", "2"], tree, timeout=7200)
        if r.returncode != 0:
            errors = [line for line in (r.stdout + r.stderr).splitlines() if "error:" in line]
            raise RuntimeError("build failed:\n" + ("\n".join(e[:300] for e in errors[:12]) or (r.stdout + r.stderr)[-3000:]))
        return Path(tree) / ".build" / "debug" / "briglia"
    r = run(["swift", "build", "--build-system", "native", "-j", "2", "--scratch-path", str(scratch)], tree, timeout=7200)
    if r.returncode != 0:
        errors = [line for line in (r.stdout + r.stderr).splitlines() if "error:" in line]
        raise RuntimeError("build failed:\n" + ("\n".join(errors[:12]) or (r.stdout + r.stderr)[-3000:]))
    out = run(["swift", "build", "--build-system", "native", "--scratch-path", str(scratch), "--show-bin-path"], tree).stdout.strip()
    return Path(out) / "briglia"


def copy_tree(source, target):
    """A copy of a source folder; on macOS as clones (no blocks until a file changes)."""
    if MAC and subprocess.run(["/bin/cp", "-c", "-R", str(source), str(target)], capture_output=True).returncode == 0:
        return
    shutil.rmtree(target, ignore_errors=True)
    shutil.copytree(source, target)


RESTORE_RECORD = ROOT / ".build" / "host-contract-break.restore"


def sources_modified():
    r = subprocess.run(["git", "status", "--porcelain", "--", "TelegramConcierge", "BrigliaLink", "Package.swift", "Package.resolved"],
                       cwd=ROOT, capture_output=True, text=True)
    # Breaks may change scripts too (the installer): tracked files there must
    # be unmodified (Python's caches beside them do not count).
    s = subprocess.run(["git", "status", "--porcelain", "--untracked-files=no", "--", "scripts"],
                       cwd=ROOT, capture_output=True, text=True)
    if r.returncode != 0 or s.returncode != 0:
        return "git status failed"
    return (r.stdout + s.stdout).strip()


def restore_leftover():
    """A file an earlier in-place run was killed on: put back from git."""
    if RESTORE_RECORD.exists():
        for rel in RESTORE_RECORD.read_text(encoding="utf-8").split("\n"):
            rel = rel.strip()
            if rel:
                subprocess.run(["git", "checkout", "--", rel], cwd=ROOT, capture_output=True)
                print(f"· put back {rel} (left by an interrupted run)", flush=True)
        RESTORE_RECORD.unlink()


class Interrupted(BaseException):
    pass


# On macOS the default profile's preferences follow the EXECUTABLE NAME, not
# the XDG roots: a binary named `briglia` would read and write the live
# assistant's domain. Every selftest therefore runs through a hard link (copy as
# fallback) with this private name, refreshed after each build, and the domain
# is deleted at the end.
PRIVATE_NAME = f"briglia-host-breaks-{os.getpid()}"


def private_binary(binary, workdir):
    """The freshly built binary under the private name, inside the scratch directory."""
    # In place the resource bundle sits beside the binary: the link goes there.
    linked = (Path(binary).parent if IN_PLACE else Path(workdir)) / PRIVATE_NAME
    if linked.exists() or linked.is_symlink():
        linked.unlink()
    try:
        os.link(binary, linked)
    except OSError:
        shutil.copy2(binary, linked)
    return linked


def forget_private_domain():
    if sys.platform == "darwin":
        subprocess.run(["defaults", "delete", PRIVATE_NAME], capture_output=True)
        plist = Path.home() / "Library" / "Preferences" / f"{PRIVATE_NAME}.plist"
        if plist.exists():
            plist.unlink()


def selftest(binary, workdir, command, only=None):
    name = Path(binary).name
    if name != PRIVATE_NAME or name == "briglia":
        raise RuntimeError(f"refusing to launch {name!r}: selftests run only under the private name {PRIVATE_NAME}")
    env = {k: v for k, v in os.environ.items() if not k.startswith("BRIGLIA_") and k != "HOSTS_ONLY"}
    env["XDG_CONFIG_HOME"] = str(Path(workdir) / "outer-config")
    env["XDG_DATA_HOME"] = str(Path(workdir) / "outer-data")
    if command.startswith("py:"):
        # A script witness, run in the tree (the repository in place, else
        # the copy, which carries scripts/), given the private-name binary.
        tree = ROOT if IN_PLACE else Path(workdir) / "tree"
        return run(["/bin/sh", "-c", command[3:].replace("{binary}", str(binary))], tree, timeout=1800, env=env)
    return run([str(binary)] + command.split(), workdir, timeout=1800, env=env)


def isolation_selftest():
    """Offline: the runner never launches a binary named `briglia` (stubbed launcher)."""
    global run
    seen = []
    real = run
    run = lambda cmd, cwd, timeout=None, env=None: seen.append(cmd) or subprocess.CompletedProcess(cmd, 0, "", "")
    work = Path(tempfile.mkdtemp(prefix="briglia-host-iso-"))
    try:
        fake = work / "briglia"
        fake.write_text("#!/bin/sh\nexit 0\n")
        refused = False
        try:
            selftest(fake, work, group("units"))
        except RuntimeError:
            refused = True
        linked = private_binary(fake, work)
        selftest(linked, work, group("units"))
        ok = refused and len(seen) == 1 and Path(seen[0][0]).name == PRIVATE_NAME and seen[0][1:] == group("units").split()
        print(("✔" if ok else "✖") + " ISO1 the runner refuses a binary named briglia and launches only the private name"
              + ("" if ok else f" (refused {refused}, launched {seen})"))
        return 0 if ok else 1
    finally:
        run = real
        shutil.rmtree(work, ignore_errors=True)


def mutate(tree, rel, old, new):
    path = tree / rel
    text = path.read_text(encoding="utf-8")
    if text.count(old) != 1:
        raise RuntimeError(f"break anchor moved: {rel}: {old[:80]!r} (found {text.count(old)})")
    path.write_text(text.replace(old, new), encoding="utf-8")
    return text


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep-build")
    ap.add_argument("--in-place", action="store_true")
    ap.add_argument("--only")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--check-anchors", action="store_true")
    ap.add_argument("--isolation-selftest", action="store_true")
    args = ap.parse_args()
    if args.isolation_selftest:
        return isolation_selftest()
    labels = [b[0].split()[0] for b in BREAKS]
    assert len(labels) == len(set(labels)), "duplicate break labels"
    if args.check_anchors:
        bad = 0
        for entry in BREAKS:
            for rel, old, new in edits_of(entry):
                n = (ROOT / rel).read_text(encoding="utf-8").count(old)
                if n != 1 or old == new:
                    bad += 1
                    print(f"✖ {entry[0]}: anchor in {rel} found {n} time(s)" + (" (no-op)" if old == new else ""))
                    break
        print(f"{len(BREAKS) - bad}/{len(BREAKS)} anchors unique")
        return 1 if bad else 0
    wanted = [b for b in BREAKS if MAC or not b[6]]
    if args.only:
        chosen = set(args.only.split(","))
        wanted = [b for b in BREAKS if b[0].split()[0] in chosen]
        unknown = chosen - {b[0].split()[0] for b in wanted}
        if unknown or not wanted:
            print(f"✖ --only names no known break: {sorted(unknown) or args.only}")
            return 2
    unseen = {"HB242", "HB243", "HB246"} & {b[0].split()[0] for b in wanted}
    if unseen and os.geteuid() == 0:
        print(f"✖ {', '.join(sorted(unseen))} need an ordinary user: root may write in every folder")
        return 2
    global IN_PLACE
    IN_PLACE = args.in_place
    work = Path(tempfile.mkdtemp(prefix="briglia-host-breaks-"))
    if IN_PLACE:
        restore_leftover()
        dirty = sources_modified()
        if dirty:
            print("✖ --in-place needs unmodified sources (commit or stash first):\n" + dirty[:600])
            shutil.rmtree(work, ignore_errors=True)
            return 2
        tree = ROOT
        scratch = ROOT / ".build"
    else:
        tree = work / "tree"
        tree.mkdir()
        for name in ["Package.swift", "Package.resolved"]:
            shutil.copy2(ROOT / name, tree / name)
        copy_tree(ROOT / "TelegramConcierge", tree / "TelegramConcierge")
        copy_tree(ROOT / "BrigliaLink", tree / "BrigliaLink")
        copy_tree(ROOT / "scripts", tree / "scripts")
        scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = executed = 0
    kinds = {}
    preconditions = break_matcher.precondition_lines(ROOT, ["TelegramConcierge/CLI/HostContractSelftest*.swift"])
    try:
        binary = private_binary(build(tree, scratch), work)
        for command in sorted({b[5] for b in wanted}):
            r = selftest(binary, work, command)
            ok = r.returncode == 0
            print(("✔" if ok else "✖") + f" positive control: the unmodified copy passes {command}", flush=True)
            if not ok:
                print((r.stdout + r.stderr)[-3000:])
                return 1
        for entry in wanted:
            label, check, _, _, _, command, only = entry
            edits = edits_of(entry)
            rels = sorted({rel for rel, _, _ in edits})
            if IN_PLACE:
                RESTORE_RECORD.write_text("\n".join(rels), encoding="utf-8")
            originals = {rel: (tree / rel).read_text(encoding="utf-8") for rel in rels}
            try:
                for rel, old, new in edits:   # inside the try: the finally puts the files back whatever happens next
                    mutate(tree, rel, old, new)
                binary = private_binary(build(tree, scratch), work)
                try:
                    r = selftest(binary, work, command, only)
                except subprocess.TimeoutExpired:
                    executed += 1
                    failures += 1
                    print(f"✖ {label}: the selftest hung (timeout)", flush=True)
                    continue
                out = r.stdout + r.stderr
                verdict = break_matcher.judge(unindented(out), r.returncode, check, preconditions)
                executed += 1
                kinds[verdict] = kinds.get(verdict, 0) + 1
                if verdict in ("assertion", "precondition"):
                    print(f"✔ caught: {label}  [{check}]" + ("  (on a precondition line)" if verdict == "precondition" else ""), flush=True)
                else:
                    failures += 1
                    print(f"✖ NOT caught: {label}  [{check}] (exit {r.returncode})", flush=True)
                    LOGS.mkdir(parents=True, exist_ok=True)
                    (LOGS / (label.split()[0] + ".log")).write_text(out, encoding="utf-8")
                    print(f"  output kept: {LOGS / (label.split()[0] + '.log')}", flush=True)
                    if args.verbose:
                        print(out[-2500:])
            except RuntimeError as e:
                failures += 1
                executed += 1
                print(f"✖ {label}: {str(e)[:1500]}", flush=True)
            finally:
                for rel, text in originals.items():
                    (tree / rel).write_text(text, encoding="utf-8")
                if IN_PLACE and RESTORE_RECORD.exists():
                    RESTORE_RECORD.unlink()
        break_matcher.report(executed, failures, kinds)
        return 1 if failures else 0
    except (KeyboardInterrupt, Interrupted) as stop:
        print(f"✖ interrupted ({stop or 'Ctrl-C'}); the sources are put back", flush=True)
        return 130
    finally:
        forget_private_domain()
        if IN_PLACE:
            left = sources_modified()
            print(("✔ RESTORE the sources are unmodified (git)" if not left else "✖ RESTORE the sources differ from git:\n" + left[:600]), flush=True)
            for stale in (ROOT / ".build" / "debug").glob("briglia-host-breaks-*"):
                stale.unlink()
            # The repository's build is the unmodified tree's again.
            try:
                build(ROOT, scratch)
                print("✔ REBUILD the unmodified tree is built again", flush=True)
            except (RuntimeError, subprocess.TimeoutExpired) as e:
                print(f"✖ REBUILD failed: {str(e)[:400]}", flush=True)
            shutil.rmtree(work, ignore_errors=True)
        elif not args.keep_build:
            shutil.rmtree(work, ignore_errors=True)
        else:
            shutil.rmtree(tree, ignore_errors=True)


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
