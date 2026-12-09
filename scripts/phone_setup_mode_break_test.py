#!/usr/bin/env python3
"""Deliberate breaks for setup mode (phone polish plan v9, Part B: start with no AI provider).

Method (as scripts/phone_channel_break_test.py): copy the tree to a scratch
directory, build the real binary once (positive control: every section used
passes), then apply one mutation at a time, rebuild incrementally and run
`__setup-mode-selftest --only <section>`; the NAMED check must be reported
failed (a line starting with the mark and the check's code, judged by
break_matcher), not merely a non-zero exit. A `scan` break runs
`scripts/model_request_scan.py` on the mutated copy instead and requires its
BACKSTOP line. A mutation that does not compile, or whose anchor is not found
exactly once, counts as a failure of this script. The repository is never
modified; the selftest runs offline, on the loopback interface, in its own
scratch home and preference domain.

Usage: python3 scripts/phone_setup_mode_break_test.py [--keep-build DIR] [--only PB1,PB2] [--check-anchors] [--verbose]
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import break_matcher  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
LINUX_JOBS = ["-j", "2"] if sys.platform.startswith("linux") else []
S = "TelegramConcierge/Services/"
READINESS = S + "ProviderReadiness.swift"
AFFINITY = S + "SessionAffinity.swift"
SETUP = S + "ConversationManager+SetupMode.swift"
MAIN = S + "ConversationManager.swift"
INBOUND = S + "ConversationManager+Inbound.swift"
CHANNELS = S + "ConversationManager+Channels.swift"
MIDTURN = S + "ConversationManager+MidTurn.swift"
PERSISTENCE = S + "ConversationManager+Persistence.swift"
AMBIENT = S + "ConversationManager+Ambient.swift"
CONTROL = S + "ConversationManager+ControlCommands.swift"
MODEL = S + "ConversationManager+ModelCommands.swift"
SETTINGS = S + "ConversationManager+SettingsWriter.swift"
BARRIER = S + "ConversationManager+UpgradeBarrier.swift"
WRITER = S + "Settings/SettingsWriter.swift"
WRITERSIWC = S + "Settings/SettingsWriter+SIWC.swift"
SHARING = S + "SubscriptionSharing.swift"
SIWCLIFE = S + "SIWC/SIWCLifecycle.swift"
ORSERVICE = S + "OpenRouterService.swift"
MANAGEDBOTS = S + "ConversationManager+ManagedBots.swift"
COSTLOOKUP = S + "CutRequestCostLookup.swift"
SETTINGSWRITER = S + "Settings/SettingsWriter.swift"
PAIRING = S + "ConversationManager+PhonePairing.swift"
PRUNESUMMARIES = S + "ConversationManager+PruneSummaries.swift"
MENUASSISTANTS = "TelegramConcierge/CLI/Menu/MenuAssistants.swift"
COMMAND = "__setup-mode-selftest"

# (label, the check that must fail, file, old, new, section or "scan")
BREAKS = [
    # ---- the backstop (§1.5)
    ("PB1 headers() sends without the readiness guard", "SX1", AFFINITY,
     "        try ProviderReadiness.backstop(lane: lane)\n        var headers", "        var headers", "backstop"),
    ("PB2 decorate() loses its own guard (the scan's text rule)", "BACKSTOP", AFFINITY,
     "        try ProviderReadiness.backstop(lane: lane)\n        guard let url = request.url else { return }",
     "        guard let url = request.url else { return }", "scan"),
    ("PB3 every lane is exempt like .probe", "SX1", READINESS,
     "        if case .probe = lane { return }\n", "        return\n", "backstop"),
    ("PB4 .probe is refused too", "SX2", READINESS,
     "        if case .probe = lane { return }\n", "", "backstop"),
    ("PB5 the full-mode alert fires on every refusal", "SX6", READINESS,
     "        let fire = alertsArmed && !alertOpen\n", "        let fire = alertsArmed\n", "backstop"),
    ("PB6 ProviderNotReady gets the generic failure text", "SM5", MIDTURN,
     "        if error is ProviderNotReady { return SetupModeText.turnFailure }\n", "", "readiness"),
    # ---- the decision and the start points (§1.2)
    ("PB7 init does not decide setup mode", "SM10", MAIN,
     "            runMode = .setup\n            print(\"[ConversationManager] No usable main AI provider", "            print(\"[ConversationManager] No usable main AI provider", "intake"),
    ("PB8 init runs the job pass in setup mode", "SM34", MAIN,
     "        if runMode == .full { reconcileJobRecords() }", "        reconcileJobRecords()", "recovery"),
    ("PB9 the archive block runs in setup mode", "SX11", INBOUND,
     "        if runMode == .full {\n            await runArchiveStartBlock()\n        }", "        await runArchiveStartBlock()", "switch"),
    ("PB10 setup mode restores the attachments into the ordinary buffers", "SM23", INBOUND,
     "        } else {\n            restoreDeferredInboundBuffersForSetup()\n        }", "        } else {\n            restorePendingInboundBuffers()\n        }", "recovery"),
    ("PB11 setup mode runs the mid-turn queue recovery", "SM28", INBOUND,
     "        } else {\n            loadMidTurnQueueForSetup()\n        }", "        } else {\n            recoverPersistedMidTurnMessages()\n        }", "recovery"),
    ("PB12 setup mode runs the recovery executions", "SM32", INBOUND,
     "        if runMode == .full {\n            runStartupRecoveryExecutions()\n        }", "        runStartupRecoveryExecutions()", "recovery"),
    ("PB13 the poll-loop producers run in setup mode", "SM36", INBOUND,
     "                    let producersRun = runMode == .full\n", "                    let producersRun = true\n", "recovery"),
    ("PB14 the kept attachments are not written back", "SM24", SETUP,
     "        guard let deferred = setupDeferredInbound else { return ordinary }\n        return PendingInboundBuffers(",
     "        guard let deferred = setupDeferredInbound else { return ordinary }\n        _ = deferred\n        return ordinary\n        return PendingInboundBuffers(", "recovery"),
    # ---- intake (§1.2)
    ("PB15 the inbound core starts a turn in setup mode", "SM11", INBOUND,
     "        if runMode != .full {\n            return await acceptInboundInSetupMode(item, via: transport)\n        }\n", "", "intake"),
    ("PB16 the app path starts a turn in setup mode", "SM14", CHANNELS,
     "        if runMode != .full {\n            messages.append(userMessage)", "        if runMode == .starting {\n            messages.append(userMessage)", "intake"),
    ("PB17 /prune runs in setup mode", "SM18", MODEL,
     "        guard runMode == .full else {\n            print(\"[ConversationManager] /prune refused", "        guard runMode != .starting else {\n            print(\"[ConversationManager] /prune refused", "intake"),
    ("PB18 the email callback delivers in setup mode", "SM21", AMBIENT,
     "        guard runMode == .full else {\n            print(\"[ConversationManager] Holding \\(emails.count) email notice(s): Briglia's AI work",
     "        guard runMode != .starting else {\n            print(\"[ConversationManager] Holding \\(emails.count) email notice(s): Briglia's AI work", "intake"),
    ("PB19 /status has no setup line", "SM20", MODEL,
     "        if let modeLines = runModeStatusLines() { testWarning", "        if let modeLines = Optional<[String]>.none { testWarning", "intake"),
    # ---- the switch (§1.3)
    ("PB20 the switch does not refresh the credentials first", "SX14", SETUP,
     "        await refreshServiceCredentials(force: true)\n        // Then the skipped steps", "        // Then the skipped steps", "switch"),
    ("PB21 the switch does not merge the kept attachments back", "SM26", SETUP,
     "        startPoint(\"attachments\")\n        mergeDeferredInboundBuffers()\n", "        startPoint(\"attachments\")\n", "recovery"),
    ("PB22 the setup-loaded queue entries stay in memory (delivered twice)", "SM31", SETUP,
     "            pendingMidTurnMessages.removeAll { loaded.contains($0.id) }\n", "", "recovery"),
    ("PB23 a settings commit does not schedule the switch", "SX15", SETTINGS,
     "        if runMode == .setup { scheduleFullModeEntry() }\n        guard settingsWriterStorage", "        guard settingsWriterStorage", "switch"),
    ("PB24 the switch starts while an exit is pending", "SX18", SETUP,
     "        if archiveExitPending || phoneExitPending { return \"a restart or an update is pending\" }\n", "", "switch"),
    ("PB25 the switch starts while admission is paused", "SX19", SETUP,
     "        if admissionPaused { return \"admission is paused for an update\" }\n", "", "switch"),
    ("PB26 the switch starts under the settings token", "SX20", SETUP,
     "            if writer.gate.isHeld { return \"a settings change is in progress\" }\n", "", "switch"),
    ("PB27 the switch starts under the restore gate", "SX21", SETUP,
     "        if isRestoringMind { return \"a memory replacement holds the restore gate\" }\n", "", "switch"),
    ("PB28 the switch starts in a storage stall", "SX22", SETUP,
     "        if stalledConfirmUpdateId != nil { return \"storage problems\" }\n", "", "switch"),
    ("PB29 the switch starts during an update", "SX23", SETUP,
     "        if let barrier = UpgradeBarrier.current(.live), barrier.isActive { return \"an update is in progress\" }\n", "", "switch"),
    ("PB30 a Mind restore begins while .starting", "SX26", PERSISTENCE,
     "        guard !admissionPaused, !isRestoringMind, runMode != .starting,", "        guard !admissionPaused, !isRestoringMind,", "switch"),
    ("PB31 settings commits are admitted while .starting", "SX27", SETTINGS,
     "        if runMode == .starting { return Self.startingRefusal }\n", "", "switch"),
    ("PB32 the upgrade monitor parks while .starting", "SX28", BARRIER,
     "        if runMode == .starting { return \"startup setup\" }\n", "", "switch"),
    # PB33 retired in round 6: the command admission (round 4) refuses
    # /restart during .starting before its handler, so SX0 can no longer
    # see the handler's own check (kept as defence in depth).
    # PB34 retired after Part B (release gate on 07774934, 2026-12-02; caught
    # at dc80d11c, before the round-4 command admission existed): the command
    # admission (round 4) refuses /deleteuserdata during .starting before its
    # handler, so SX31 can no longer see the handler's own check (kept as
    # defence in depth). PB81 lifts both layers at once, so SX31 still proves
    # /deleteuserdata is refused while .starting.
    ("PB81 /deleteuserdata passes both the command admission and its own check while .starting", "SX31", CONTROL,
     ('    static let commandsDuringStarting: Set<String> = commandsDuringMemoryReplacement.union(["/prune", "/pulisci"])\n',
      '            // Phone polish §1.3: never while `enterFullMode` runs.\n            guard runMode != .starting else {\n                try? await sendText(Self.startingRefusal)\n                return\n            }\n            guard stalledConfirmUpdateId == nil else {\n                try? await sendText("✖ Briglia can\'t persist state to disk right now (writes failing — check disk space); /deleteuserdata'),
     ('    static let commandsDuringStarting: Set<String> = commandsDuringMemoryReplacement.union(["/prune", "/pulisci", "/deleteuserdata"])\n',
      '            guard stalledConfirmUpdateId == nil else {\n                try? await sendText("✖ Briglia can\'t persist state to disk right now (writes failing — check disk space); /deleteuserdata'), "switch"),
    # ---- removal policy (§1.4) and the wipe line
    ("PB35 the writer's prepared commit lets the last provider go", "RP7", WRITER,
     "                return .refused(why, code: \"last_provider\")\n", "                _ = why\n", "removal"),
    ("PB36 Sign in with ChatGPT logout of the last provider proceeds", "RP13", WRITERSIWC,
     "        if let why = Self.siwcLogoutRemovalRefusal(store: store, clientId: target.clientId) { return .refused(why) }\n", "", "removal"),
    ("PB37 the rule refuses offline too", "RP6", READINESS,
     "        guard enforcesRemoval else { return nil }\n        guard readyForRemoval", "        guard readyForRemoval", "readiness"),
    ("PB38 a ChatGPT route counts as ready without its login", "RP4", READINESS,
     "        return ChatGPTRoute.isSIWCSelected(stored: stored) ? login.siwcLogin : login.legacyLogin\n", "        return true\n", "readiness"),
    ("PB39 a wipe that reported a failure still adds a line", "WL4", READINESS,
     "        guard chatgptWasActive, !outcome.failed else { return nil }\n", "        guard chatgptWasActive else { return nil }\n", "readiness"),
    ("PB40 the wipe line ignores the resulting readiness (kind)", "WL1", READINESS,
     "        if ProviderReadiness.isReady(after) {\n            return facts.signedOut ? wipeSignedOutStillReady : nil\n        }\n", "", "readiness"),
    # ---- the wipe's outcome facts and its line, end to end (round-9 notes)
    ("PB41 the default-scope legacy sign-out counts a store with no login as signed out", "WL13", SHARING,
     "        if others.isEmpty {\n            do { if let state = try store.read() { try await store.logout(); if state.credential != nil { result.outcome.legacySignedOut = true } } }", "        if others.isEmpty {\n            do { if let state = try store.read() { try await store.logout(); _ = state; result.outcome.legacySignedOut = true } }", "multi:setupwipe"),
    ("PB42 the SIWC step reports signed out when the store held no live login", "WF2b", SIWCLIFE,
     "        if hadLogin, !tombstones.isEmpty { result.signedOut = true }\n", "        _ = hadLogin; if !tombstones.isEmpty { result.signedOut = true }\n", "siwc:c-wipe"),
    ("PB43 the SIWC step reports the selection cleared whenever the clear returns", "WF1", SIWCLIFE,
     "            if wasActive, !activeSIWCRuntime(KeychainHelper.loadSnapshot()) { result.selectionCleared = true }\n",
     "            _ = wasActive; result.selectionCleared = true\n", "siwc:c-wipe"),
    ("PB44 the never-multi legacy sign-out counts a store with no login as signed out", "WL15", SHARING,
     "            // Never-multi: unchanged.\n            do { if let state = try store.read() { try await store.logout(); if state.credential != nil { result.outcome.legacySignedOut = true } } }", "            // Never-multi: unchanged.\n            do { if let state = try store.read() { try await store.logout(); _ = state; result.outcome.legacySignedOut = true } }", "removal"),
    ("PB45 /deleteuserdata computes the line but never sends it", "WL14", PERSISTENCE,
     "            lastWipeNotes.append(line)\n", "            _ = line\n", "removal"),
    ("PB46 generateResponse fails with its own not-configured error before the backstop", "SX8", ORSERVICE,
     "        try ProviderReadiness.backstop(lane: lane)\n        guard execution != nil || isCustomEndpoint || !apiKey.isEmpty else {",
     "        guard execution != nil || isCustomEndpoint || !apiKey.isEmpty else {", "backstop"),
    ("PB48 OpenRouter counts as ready without a stored key", "SX33", READINESS,
     "            return value(KeychainHelper.openRouterApiKeyKey).isEmpty ? \"Please configure your OpenRouter API key\" : nil\n",
     "            return nil\n", "backstop"),
    ("PB47 a local (keyless) server needs a key to count as ready", "SM38", READINESS,
     "            return value(KeychainHelper.lmStudioModelKey).isEmpty ? \"Please configure your local model name\" : nil\n",
     "            return value(KeychainHelper.lmStudioModelKey).isEmpty || value(KeychainHelper.openAICompatibleApiKeyKey).isEmpty ? \"Please configure your local model name\" : nil\n", "readiness"),
    # Codex Part B round 1 corrections.
    ("PB49 a ready-at-init start falls back to setup mode in configure (R1-2)", "SM39", SETUP,
     "        if let problem, runMode == .full {\n",
     "        if let problem, runMode == .full {\n            runMode = .setup\n", "recovery"),
    # PB50 and PB51 retired in round 3: the R2-1 entry check refuses /model
    # before either settings-token path, so SX35/SX36 can no longer see the
    # post-acquire guards (kept as defence in depth, without a witness).
    ("PB52 the wipe line ignores whether a login was kept (R1-3)", "WL16", READINESS,
     "        case (false, true): return facts.loginKept ? wipeSelectionCleared : nil\n",
     "        case (false, true): return wipeSelectionCleared\n", "readiness"),
    ("PB53 the legacy wipe always reports the shared login kept (R1-3)", "WL17", SHARING,
     "    private static func noteMachineLoginKept(_ result: inout WipeResult) {\n",
     "    private static func noteMachineLoginKept(_ result: inout WipeResult) {\n        if !result.outcome.legacyLoginKept { result.outcome.legacyLoginKept = true; return }\n", "multi:setupwipe"),
    ("PB54 the SIWC wipe always reports the shared login kept (R1-3)", "WF6b", SIWCLIFE,
     "    static func noteLoginKept(_ store: SIWCStore, into result: inout Result) {\n",
     "    static func noteLoginKept(_ store: SIWCStore, into result: inout Result) {\n        if !result.loginKept { result.loginKept = true; return }\n", "siwc:c-wipe"),
    ("PB55 a shared SIWC extra never reports the shared login kept (R1-3)", "WF6", SIWCLIFE,
     "            clear(ctx, into: &result)\n            if selectionWasShared { noteLoginKept(ctx.machineStore, into: &result) }\n            if hasState(ctx.machineStore) {\n",
     "            clear(ctx, into: &result)\n            if hasState(ctx.machineStore) {\n", "siwc:c-wipe"),
    ("PB56 the full-mode poll look never clears the alert (R1 note)", "SX37", SETUP,
     "              ProviderReadiness.isReady(KeychainHelper.loadSnapshot()) else { return }\n        ProviderReadiness.noteReadinessReturned()\n",
     "              ProviderReadiness.isReady(KeychainHelper.loadSnapshot()) else { return }\n", "backstop"),
    ("PB57 a stopped run's late success records an answered result (Part A note a)", "LE5", MIDTURN,
     "        if let runId, activeRunId == runId { mainModelAnsweredRun = runId }\n",
     "        if let runId { mainModelAnsweredRun = runId }\n", "mw:polish"),
    ("PB58 the no-credits sentence carries the provider's own text (Part A note c, LE6 positive control)", "LE6", MIDTURN,
     "        if error is ProviderPaymentRequired {\n            return \"💳 The AI provider says there are no credits left on the account. Details: /status\"\n",
     "        if let paid = error as? ProviderPaymentRequired {\n            return \"💳 \" + paid.technical\n", "mw:polish"),
    # Codex Part B round 2 corrections.
    ("PB59 commands outside the settings-token list run while .starting (R2-1)", "SX38", CONTROL,
     "        if isCommand, !Self.commandsDuringStarting.contains(token) {\n",
     "        if isCommand, !Self.commandsDuringStarting.contains(token), false {\n", "switch"),
    ("PB60 the switch starts while a command is in progress (R2-1)", "SX41", SETUP,
     "        if switchSensitiveWork > 0 { return \"a command or another change is in progress\" }\n",
     "        _ = switchSensitiveWork\n", "switch"),
    ("PB61 the SIWC kept fact counts token presence, not usability (R2-2)", "WF7", SIWCLIFE,
     "              store.usability(record, registration: registration, key: try? store.integrityKey(create: false)) == .usable else { return }\n        result.loginKept = true\n",
     "              record.tokens != nil else { return }\n        _ = registration\n        result.loginKept = true\n", "siwc:c-wipe"),
    ("PB62 the SIWC kept fact ignores an own-scope selection (R2-2)", "WF9", SIWCLIFE,
     "        let selectionWasShared = !(ctx.isExtra && ctx.scopeOwn)\n",
     "        let selectionWasShared = true\n", "siwc:c-wipe"),
    ("PB63 the legacy kept fact ignores an own-scope selection (R2-2)", "WL18", SHARING,
     "        let selectionWasShared = !(AssistantProfile.isExtra && scope() == .own)\n",
     "        let selectionWasShared = true\n", "multi:setupwipe"),
    # Codex Part B round 3 corrections (the switch's one admission).
    ("PB64 the switch's one admission never refuses (the choke point)", "SX42", SETUP,
     "        guard runMode != .starting else { return false }\n        switchSensitiveWork += 1\n",
     "        switchSensitiveWork += 1\n", "switch"),
    ("PB65 the app stop button is admitted but not counted (the switch may start under it)", "SX44", CHANNELS,
     "        guard beginSwitchSensitive() else { return Self.startingRefusal }\n        defer { endSwitchSensitive() }\n",
     "        if runMode == .starting { return Self.startingRefusal }\n", "switch"),
    ("PB66 commands are recognised on the raw text (leading whitespace slips past)", "SX42", CONTROL,
     "        let isCommand = token.hasPrefix(\"/\")\n",
     "        let isCommand = text.hasPrefix(\"/\")\n", "switch"),
    ("PB67 the app stop button bypasses the switch's admission", "SX42", CHANNELS,
     "        guard beginSwitchSensitive() else { return Self.startingRefusal }\n        defer { endSwitchSensitive() }\n",
     "", "switch"),
    ("PB68 a managed-bot creation is not admitted (starts while the switch runs)", "W1", MANAGEDBOTS,
     "        guard beginSwitchSensitive() else { return false }\n        let manager = ownBotToken\n",
     "        let manager = ownBotToken\n", "s4:switch"),
    ("PB69 a Telegram tap is not admitted", "SX42", CONTROL,
     "        guard beginSwitchSensitive() else {\n            try? await telegramService.answerCallbackQuery(id: query.id, text: Self.startingRefusal, showAlert: true)\n            return\n        }\n        defer { endSwitchSensitive() }\n",
     "", "switch"),
    # Codex Part B round 4 corrections.
    ("PB70 /status reads (and repairs) the charge ledger during the switch", "SX47", MODEL,
     "        if spendAdmitted, let paused = statusSpendPauseLine() { contextLine += \"\\n\" + paused }\n",
     "        if let paused = statusSpendPauseLine() { contextLine += \"\\n\" + paused }\n", "switch"),
    ("PB71 /status is not counted (the switch may start under it)", "SX48", MODEL,
     "        let spendAdmitted = beginSwitchSensitive()\n",
     "        let spendAdmitted = runMode != .starting\n", "switch"),
    ("PB72 the cut-request lookup ignores a refused admission", "SX49", COSTLOOKUP,
     "            guard await admit() else { running = false; return }\n",
     "            _ = await admit()\n", "switch"),
    ("PB73 the cut-request lookup ends its admission before its writes", "SX50", COSTLOOKUP,
     "            await ToolChargeLedger.reconcileCutRequestRecords(lookupRecord: CutRequestCostLookup.lookupRecord)\n            running = false\n            await end()\n",
     "            await end()\n            await ToolChargeLedger.reconcileCutRequestRecords(lookupRecord: CutRequestCostLookup.lookupRecord)\n            running = false\n", "switch"),
    ("PB74 a settings commit flushes before the switch's refusal", "SX42", SETTINGSWRITER,
     "        if let why = host?.switchRefusal() {\n            var r = SettingsCommitResult.refused(why); r.code = \"admission\"; r.preDecision = true\n            return r\n        }\n",
     "", "switch"),
    ("PB75 a staged apply flushes before the switch's refusal", "SX42", SETTINGSWRITER,
     "        if host.switchRefusal() != nil { return nil }\n",
     "", "switch"),
    ("PB76 a phone link reset is not admitted", "MZ0", PAIRING,
     "        guard beginSwitchSensitive() else { return PhoneAnswer(ok: false, code: \"starting\", message: Self.startingRefusal) }\n        defer { endSwitchSensitive() }\n",
     "", "pc:manager-reset"),
    # Codex Part B round 5 (R5-1) and the round-6 sweep.
    ("PB77 /switchbot discovery is not counted by the switch's admission", "W6", CONTROL,
     "        let admitted = beginSwitchSensitive()\n        botSwitchDiscoveryTask = Task { [weak self] in\n",
     "        let admitted = false\n        botSwitchDiscoveryTask = Task { [weak self] in\n", "s4:switch"),
    ("PB78 the summary-retention idle pass runs during the switch", "SX54", PRUNESUMMARIES,
     "        if runMode == .starting { return \"switching to full mode\" }\n",
     "", "switch"),
    ("PB79 the bot-identity refresh writes during the switch", "W8", MANAGEDBOTS,
     "            while !self.beginSwitchSensitive() {\n                try? await Task.sleep(nanoseconds: 200_000_000)\n                if Task.isCancelled { return }\n            }\n            defer { self.endSwitchSensitive() }\n",
     "", "s4:switch"),
    ("PB80 the default assistant's own rename bypasses the menu admission", "P12", MENUASSISTANTS,
     "        guard await env.assistants.admit() else { return (false, assistantGateMessage) }\n        do {\n            let result = try await assistantActionBody(action, body, checkpoint: checkpoint)\n",
     "        let ownRename = action == \"assistant_rename\" && ((body[\"profile\"] as? String) ?? \"\") == AssistantProfile.defaultName\n        if !ownRename { guard await env.assistants.admit() else { return (false, assistantGateMessage) } }\n        do {\n            let result = try await assistantActionBody(action, body, checkpoint: checkpoint)\n", "s4:menu"),
]


def run(cmd, cwd, timeout=None, env=None):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)


def build(tree, scratch):
    r = run(["swift", "build", "--build-system", "native", *LINUX_JOBS, "--scratch-path", str(scratch)], tree, timeout=3600)
    if r.returncode != 0:
        errors = [line for line in (r.stdout + r.stderr).splitlines() if "error:" in line]
        raise RuntimeError("build failed:\n" + ("\n".join(errors[:12]) or (r.stdout + r.stderr)[-3000:]))
    out = run(["swift", "build", "--build-system", "native", "--scratch-path", str(scratch), "--show-bin-path"], tree).stdout.strip()
    return Path(out) / "briglia"


def selftest(binary, workdir, section):
    refuse_live_name(binary)
    env = {k: v for k, v in os.environ.items() if not k.startswith("BRIGLIA_")}
    env["BRIGLIA_BLOB_GUARD"] = "1"
    env["XDG_CONFIG_HOME"] = str(Path(workdir) / "outer-config")
    env["XDG_DATA_HOME"] = str(Path(workdir) / "outer-data")
    if section.startswith("multi:"):
        cmd = [str(binary), "__multi-assistant-selftest", "--only", section.split(":", 1)[1]]
    elif section.startswith("siwc:"):
        cmd = [str(binary), "__siwc-selftest", "--only", section.split(":", 1)[1]]
    elif section.startswith("pc:"):
        cmd = [str(binary), "__phone-channel-selftest", "--only", section.split(":", 1)[1]]
    elif section.startswith("s4:"):
        cmd = [str(binary), "__stage4-selftest", "--only", section.split(":", 1)[1]]
    elif section.startswith("mw:"):
        cmd = [str(binary), "__midturn-wake-selftest", "--only", section.split(":", 1)[1]]
    else:
        cmd = [str(binary), COMMAND, "--only", section]
    return run(cmd, workdir, timeout=900, env=env)


def scan(tree):
    # (No -I: the isolation harness gives every Python child its process-name
    # guard through PYTHONPATH, and refuses `python -I`; the script is our copy.)
    return run([sys.executable, str(tree / "scripts" / "model_request_scan.py")], tree, timeout=120)


# On macOS the default profile's preferences follow the EXECUTABLE NAME, not
# the XDG roots: a binary named `briglia` would read and write the live
# assistant's domain. Every selftest therefore runs through a hard link (copy
# as fallback) with a private name, refreshed after each build, and the domain
# is deleted at the end (as phone_polish_break_test.py; Codex Part A round 2,
# note d).
PRIVATE_NAME = f"briglia-setupmode-breaks-{os.getpid()}"


def private_binary(binary, workdir):
    """The freshly built binary under the private name, inside the scratch directory."""
    linked = Path(workdir) / PRIVATE_NAME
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


def refuse_live_name(binary):
    name = Path(binary).name
    if name != PRIVATE_NAME or name == "briglia":
        raise RuntimeError(f"refusing to launch {name!r}: selftests run only under the private name {PRIVATE_NAME}")


def isolation_selftest(selftest_call):
    """Offline: the runner never launches a binary named `briglia` (stubbed launcher)."""
    global run
    seen = []
    real = run
    run = lambda cmd, cwd, timeout=None, env=None: seen.append(cmd) or subprocess.CompletedProcess(cmd, 0, "", "")
    work = Path(tempfile.mkdtemp(prefix="briglia-iso-"))
    try:
        fake = work / "briglia"
        fake.write_text("#!/bin/sh\nexit 0\n")
        refused = False
        try:
            selftest_call(fake, work)
        except RuntimeError:
            refused = True
        linked = private_binary(fake, work)
        selftest_call(linked, work)
        ok = refused and len(seen) == 1 and Path(seen[0][0]).name == PRIVATE_NAME
        print(("✔" if ok else "✖") + " ISO3 the runner refuses a binary named briglia and launches only the private name"
              + ("" if ok else f" (refused {refused}, launched {seen})"))
        return 0 if ok else 1
    finally:
        run = real
        shutil.rmtree(work, ignore_errors=True)


def pairs(old, new):
    if isinstance(old, tuple):
        assert isinstance(new, tuple) and len(old) == len(new)
        return list(zip(old, new))
    return [(old, new)]


def mutate(tree, rel, old, new):
    path = tree / rel
    text = path.read_text(encoding="utf-8")
    changed = text
    for one, other in pairs(old, new):
        if changed.count(one) != 1:
            raise RuntimeError(f"break anchor moved: {rel}: {one[:80]!r} (found {changed.count(one)})")
        changed = changed.replace(one, other)
    path.write_text(changed, encoding="utf-8")
    return text


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep-build")
    ap.add_argument("--only")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--check-anchors", action="store_true")
    ap.add_argument("--isolation-selftest", action="store_true")
    args = ap.parse_args()
    if args.isolation_selftest:
        return isolation_selftest(lambda binary, work: selftest(binary, work, "readiness"))
    labels = [b[0].split()[0] for b in BREAKS]
    assert len(labels) == len(set(labels)), "duplicate break labels"
    if args.check_anchors:
        bad = 0
        for label, _, rel, old, new, _ in BREAKS:
            text = (ROOT / rel).read_text(encoding="utf-8")
            for one, other in pairs(old, new):
                n = text.count(one)
                if n != 1 or one == other:
                    bad += 1
                    print(f"✖ {label}: anchor found {n} time(s)" + (" (no-op)" if one == other else ""))
                    break
        print(f"{len(BREAKS) - bad}/{len(BREAKS)} anchors unique")
        return 1 if bad else 0
    wanted = [b for b in BREAKS if not args.only or b[0].split()[0] in args.only.split(",")]
    work = Path(tempfile.mkdtemp(prefix="briglia-setupbreak-"))
    tree = work / "tree"
    tree.mkdir()
    for name in ("Package.swift", "Package.resolved"):
        shutil.copy2(ROOT / name, tree / name)
    for name in ("TelegramConcierge", "BrigliaLink", "scripts"):
        shutil.copytree(ROOT / name, tree / name)
    scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = executed = 0
    kinds = {}
    preconditions = break_matcher.precondition_lines(ROOT, ["TelegramConcierge/CLI/SetupModeSelftest*.swift",
                                                            "TelegramConcierge/CLI/MultiAssistantSelftest+SetupWipe.swift",
                                                            "TelegramConcierge/CLI/SIWCSelftest+StageCWipe.swift"])
    try:
        binary = private_binary(build(tree, scratch), work)
        sections = sorted({b[5] for b in wanted})
        for section in sections:
            r = scan(tree) if section == "scan" else selftest(binary, work, section)
            ok = r.returncode == 0
            what = "model_request_scan.py" if section == "scan" else f"selftest section {section}"
            print(("✔" if ok else "✖") + f" positive control: the unmodified copy passes {what}", flush=True)
            if not ok:
                print((r.stdout + r.stderr)[-3000:])
                return 1
        for label, check, rel, old, new, section in wanted:
            original = mutate(tree, rel, old, new)
            try:
                executed += 1
                if section == "scan":
                    r = scan(tree)
                    out = r.stdout + r.stderr
                    caught = r.returncode != 0 and any(line.startswith("BACKSTOP ") for line in out.splitlines())
                    kinds["assertion" if caught else "missed"] = kinds.get("assertion" if caught else "missed", 0) + 1
                    if caught:
                        print(f"✔ caught: {label}  [{check}]", flush=True)
                    else:
                        failures += 1
                        print(f"✖ NOT caught: {label}  [{check}]", flush=True)
                    continue
                binary = private_binary(build(tree, scratch), work)
                verdict = None
                out = ""
                for attempt in (1, 2):
                    try:
                        r = selftest(binary, work, section)
                    except subprocess.TimeoutExpired:
                        verdict = "hung"
                        break
                    out = r.stdout + r.stderr
                    verdict = break_matcher.judge(out, r.returncode, check, preconditions)
                    if verdict != "inconclusive":
                        break
                    print(f"  … {label}: inconclusive (a setup guard failed), attempt {attempt}", flush=True)
                if verdict == "hung":
                    print(f"✖ {label}: the selftest hung (timeout)", flush=True)
                    failures += 1
                    continue
                kinds[verdict] = kinds.get(verdict, 0) + 1
                if verdict in ("assertion", "precondition"):
                    print(f"✔ caught: {label}  [{check}]" + ("  (on a precondition line)" if verdict == "precondition" else ""), flush=True)
                else:
                    failures += 1
                    why = "INCONCLUSIVE twice: a setup guard failed" if verdict == "inconclusive" else "NOT caught"
                    print(f"✖ {why}: {label}  [{check}] (exit {r.returncode})", flush=True)
                    if args.verbose:
                        print(out[-2500:])
            except RuntimeError as e:
                failures += 1
                print(f"✖ {label}: {str(e)[:1500]}", flush=True)
            finally:
                (tree / rel).write_text(original, encoding="utf-8")
        break_matcher.report(executed, failures, kinds)
        return 1 if failures else 0
    finally:
        forget_private_domain()
        if not args.keep_build:
            shutil.rmtree(work, ignore_errors=True)
        else:
            shutil.rmtree(tree, ignore_errors=True)


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
