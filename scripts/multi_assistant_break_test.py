#!/usr/bin/env python3
"""Deliberate breaks for assistant profiles, stage 2 (MULTI_ASSISTANT_PLAN §16
item 12 and §25.10 item 12): member leases and the entry protocol, identity
transactions, removal and stop, the upgrade barrier and its journal, the
supervisor and the shared ChatGPT login.

Same method as profile_isolation_break_test.py: copy the tree to a scratch
directory, build once (positive control: every section passes), then apply
one mutation at a time, rebuild incrementally and require the named section
of `__multi-assistant-selftest` to FAIL. The repository is never modified.

Usage: python3 scripts/multi_assistant_break_test.py [--keep-build DIR] [--only Mn]
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LINUX_JOBS = ["-j", "2"] if sys.platform.startswith("linux") else []
T = "TelegramConcierge/"

BREAKS = [
    ("M1 entry does not re-check the registry after publishing its lease", "leases", T + "CLI/MemberEntry.swift",
     "        // 3. Look.\n        recheckRecord(profile)", "        // 3. Look.\n        _ = profile"),
    ("M2 starting assistants skip the settings admission check", "leases", T + "CLI/MemberEntry.swift",
     "                // 4. Settings admission.\n                settingsAdmission(profile: profile)",
     "                // 4. Settings admission.\n                _ = profile"),
    ("M3 offline setters ignore a running assistant", "identity", T + "Services/IdentityChange.swift",
     "            return MemberLeases.users(dir, assistantsOnly: true, except: ownLease).isEmpty ? nil : runningMessage",
     "            _ = dir; return nil"),
    ("M4 the barrier publishes without waiting for sessions", "upgrade", T + "CLI/UpgradeCoordinator.swift",
     "                        busy.append(\"‘\\(displayName(d.profile, settings.registryPaths))’ has \\(e.sidecar?.sessionKind ?? \"a window\") open\")",
     "                        _ = e"),
    ("M5 restart readiness ignores detached Bash jobs", "upgrade", T + "Services/ConversationManager+UpgradeBarrier.swift",
     "        if await BackgroundProcessRegistry.shared.runningBackgroundJobCount() > 0 { return \"a background command\" }",
     "        if await BackgroundProcessRegistry.shared.runningBackgroundJobCount() > 99 { return \"a background command\" }"),
    ("M6 parking uses stopPolling()", "upgrade", T + "Services/ConversationManager+UpgradeBarrier.swift",
     "    func pauseAdmission() {\n        admissionPaused = true\n",
     "    func pauseAdmission() {\n        admissionPaused = true; stopPolling()\n"),
    ("M7 journal backups deleted before commit", "upgrade", T + "CLI/UpgradeJournal.swift",
     "        j.phase = .placed; j.nextStep = nil\n",
     "        j.phase = .placed; j.nextStep = nil\n        try? fm.removeItem(at: n.backupBinary)\n"),
    ("M8 the barrier skips extra assistants", "upgrade", T + "CLI/UpgradeCoordinator.swift",
     "            for r in doc.records where r.name != AssistantProfile.defaultName {",
     "            for r in doc.records where r.name == \"-\" {"),
    ("M9 trust rule requires candidate > floor", "upgrade", T + "CLI/UpgradeCoordinator.swift",
     "        if let floor, candidate < floor {", "        if let floor, candidate <= floor {"),
    ("M10 a stuck barrier is reopened by recovery without a verified restore", "upgrade", T + "CLI/UpgradeJournal.swift",
     "            _ = write(.stuck, \"restoring the previous version failed\")",
     "            _ = write(.cancelled, \"restoring the previous version failed\")"),
    ("M11 rebind ignores the account fingerprint (D18)", "chatgpt", T + "Services/SubscriptionSharing.swift",
     "            guard oldFp == newFp else { throw SubscriptionError(differentAccountMessage(changedBy: state.signedInBy)) }",
     "            _ = newFp"),
    ("M12 the resolver gives a shared extra its own store", "chatgpt", T + "Services/SubscriptionSharing.swift",
     "        return scope() == .own ? StoragePaths.configRoot : MachinePaths.defaultConfigRoot()",
     "        return StoragePaths.configRoot"),
    ("M13 the wipe signs the shared login out while another assistant shares it", "chatgpt", T + "Services/SubscriptionSharing.swift",
     "        if others.isEmpty {\n            do { if let state = try store.read()",
     "        if true {\n            do { if let state = try store.read()"),
    ("M14 cancel ignores the pending login's owner", "chatgpt", T + "Services/SubscriptionSharing.swift",
     "        return (state.pendingLoginBy ?? AssistantProfile.defaultName) == profile",
     "        return true"),
    ("M15 stop signals an unvalidated pid", "remove", T + "CLI/ProfilesCommand+Lifecycle.swift",
     "            guard confirm?(entry) != false, validated(side) else {", "            guard confirm?(entry) != false, validated(side) || true else {"),
    ("M16 remove ignores a live member", "remove", T + "CLI/ProfilesCommand+Lifecycle.swift",
     "        if let user = users.first {", "        if let user = users.first, user.uuid == \"-\" {"),
    ("M17 the supervisor restarts an assistant stopped on purpose", "supervisor", T + "CLI/Supervisor.swift",
     "                if status == 0 || byOurSignal {", "                if byOurSignal {"),
    ("M18 owner fields written in never-multi mode", "chatgpt", T + "Services/SubscriptionSharing.swift",
     "    static var ownerTag: String? { CoordinationMode.multi ? AssistantProfile.selectedName : nil }",
     "    static var ownerTag: String? { AssistantProfile.selectedName }"),
    # Codex stage-2 round 1 (R1–R7)
    ('M19 no late enrollment when the registry appears after the instance lock', 'round2', T + 'CLI/MemberEntry.swift',
     '        guard AssistantRegistry.presence() != .absent else { return }\n        enter(role: .assistant(kind: kind))',
     '        guard AssistantRegistry.presence() != .absent else { return }\n        _ = kind'),
    ('M20 an unleased running Briglia is not detected', 'round2', T + 'CLI/MemberLease.swift',
     '        case .unknown: return true\n        case .held: break\n        }',
     '        case .unknown: return true\n        case .held: return false\n        }'),
    ('M21 parked state admits Mind operations (and, through them, browser/menu settings)', 'upgrade', T + 'Services/ConversationManager+Persistence.swift',
     '        guard !admissionPaused, !isRestoringMind,',
     '        guard !isRestoringMind,'),
    ('M22 parked state admits terminal/app commands', 'upgrade', T + 'Services/ConversationManager+ControlCommands.swift',
     '        if admissionPaused, isCommand, !Self.pausedControl(text) {',
     '        if false, admissionPaused, isCommand, !Self.pausedControl(text) {'),
    ('M23 old-image re-exec identifies the running image by its pathname (round-1 shape)', 'round2', T + 'CLI/UpgradeBarrier.swift',
     '        if ProcessInfo.processInfo.environment[reexecGuardKey] == ',
     '        if sha256(file: (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()) == rec.binarySHA256 { return }\n        if ProcessInfo.processInfo.environment[reexecGuardKey] == '),
    ('M24 a removal publishes no transaction (round-1 shape)', 'round2', T + 'Services/AssistantRegistry.swift',
     '                d.records[i].activeTx[kind.rawValue] = ActiveTx(txId: txId, phase: "reserving")',
     '                if digest != nil { d.records[i].activeTx[kind.rawValue] = ActiveTx(txId: txId, phase: "reserving") }'),
    ('M25 the scope change ignores a starting assistant', 'round2', T + 'Services/SubscriptionSharing.swift',
     '                return MemberLeases.users(dir, assistantsOnly: true, except: ownLease).isEmpty ? nil',
     '                return MemberLeases.users(dir, assistantsOnly: true, except: ownLease).isEmpty || true ? nil'),
    ('M26 a wipe without the sharing lock drops `own`', 'round2', T + 'Services/SubscriptionSharing.swift',
     "            clearBinding(&result, removeScope: false)\n            if selectionWasShared {",
     "            clearBinding(&result, removeScope: true)\n            if selectionWasShared {"),
    ('M27 a starting assistant never recovers an orphaned barrier', 'round2', T + 'CLI/MemberEntry.swift',
     '                recoverAtStartupIfOrphaned(barrier)\n',
     '                _ = barrier\n'),
    ('M28 a command already inside its handler does not count as busy', 'upgrade', T + 'Services/ConversationManager+UpgradeBarrier.swift',
     '        if browserSettingsCommandIngress - (free ? upgradeQueryIngress : 0) > (ownHandler && !free ? 1 : 0) { return "a command" }',
     '        _ = ownHandler'),
    # Codex stage-2 round 2, F1–F4 (each restores the round-2 behaviour).
    ('M29 any live assistant lease certifies the instance owner (F1)', 'round3', T + 'CLI/MemberLease.swift',
     '            return s.pid == pid && s.processStartTime == start',
     '            return true'),
    ('M30 terminal /prune runs while parked: terminal and manager guards gone (F2)', 'round3', [
        (T + 'CLI/TerminalSession.swift', '            if manager.admissionPaused {\n                print(', '            if false {\n                print('),
        (T + 'Services/ConversationManager+ModelCommands.swift',
         '        guard !admissionPaused else {\n            print("[ConversationManager] /prune refused: parked for an update")\n            try? await sendText(Self.updatingRefusal, to: Self.appChannelAddress)',
         '        guard true else {\n            print("[ConversationManager] /prune refused: parked for an update")\n            try? await sendText(Self.updatingRefusal, to: Self.appChannelAddress)'),
        (T + 'Services/ConversationManager+ModelCommands.swift',
         '        guard !admissionPaused else {\n            print("[ConversationManager] /prune refused: parked for an update")\n            try? await sendText(Self.updatingRefusal, to: address)',
         '        guard true else {\n            print("[ConversationManager] /prune refused: parked for an update")\n            try? await sendText(Self.updatingRefusal, to: address)'),
     ]),
    ('M31 the terminal does not say why /prune was refused (F2)', 'round3', T + 'CLI/TerminalSession.swift',
     '            if manager.admissionPaused {\n                print(', '            if false {\n                print('),
    ('M32 closure does not validate the committed pair (F3)', 'upgrade', T + 'CLI/UpgradeCoordinator.swift',
     '        guard UpgradeBarrier.committedPairOnDisk(barrier, paths: settings.paths) else {\n            barrier.state = .stuck',
     '        guard true || UpgradeBarrier.committedPairOnDisk(barrier, paths: settings.paths) else {\n            barrier.state = .stuck'),
    ('M33 a post-commit rollback leaves installed.json naming the removed pair (F3)', 'upgrade', T + 'CLI/UpgradeJournal.swift',
     '                   rec.binarySHA256 == j.new.binarySHA256 {', '                   rec.binarySHA256 == j.new.binarySHA256, false {'),
    ('M34 the first add publishes its record active before the unleased check (F4)', 'round3', T + 'CLI/ProfilesCommand.swift',
     "        record.state = \"adding\"\n", "        record.state = \"active\"\n"),
    ('M35 the rollback deletes a record that is not its own provisional one (F4)', 'round3', T + 'CLI/ProfilesCommand.swift',
     "            guard d.records[i].state == \"adding\", d.records[i].addingOp == op,\n                  d.records[i].generation == generation else { return false }\n            if d.lifecycle?.phase",
     "            if d.lifecycle?.phase"),
    ('M36 remove ignores an add that is still running (F4)', 'round3', T + 'CLI/ProfilesCommand+Lifecycle.swift',
     '            if d.records[i].state == "adding", let adder = d.records[i].addingOp,', '            if false, let adder = d.records[i].addingOp,'),
    ('M37 a dead provisional record blocks the upgrader forever (F4)', 'round3', T + 'CLI/UpgradeCoordinator.swift',
     '                           ProfileFileLock.probe(settings.registryPaths.txLease(op)) == .dead { continue }',
     '                           ProfileFileLock.probe(settings.registryPaths.txLease(op)) == .dead, false { continue }'),
    # Codex stage-2 round 3, G1.
    ('M38 an instance.lock that cannot be opened counts as nobody running (G1)', 'round3', T + 'CLI/MemberLease.swift',
     '            return err == ENOENT ? .free : .unknown(', '            return err != -1 ? .free : .unknown('),
    ('M39 the probe needs write access to instance.lock (G1)', 'round3', T + 'CLI/MemberLease.swift',
     '        let fd = open(path, O_RDONLY | O_CLOEXEC)\n        guard fd >= 0 else {\n            let err = errno',
     '        let fd = open(path, O_RDWR | O_CLOEXEC)\n        guard fd >= 0 else {\n            let err = errno'),
    # Stage 3 (claims, board, tripwire, heads-ups, worktree helper; A2) and the stage-2 leftovers.
    ('M40 claims ignore other assistants', 'stage3', T + 'Services/FileClaims.swift',
     '                for c in claims(of: peer, ctx) where paths.contains(c.path) {', '                for c in claims(of: peer, ctx) where false && paths.contains(c.path) {'),
    ('M41 a crashed owner still protects its files', 'stage3', T + 'Services/FileClaims.swift',
     '        return doc.claims.filter { peer.probe(lease: $0.lease) != .dead }', '        return doc.claims.filter { _ in true }'),
    ('M42 a closed scope does not release claims (A2)', 'stage3', T + 'Services/FileClaims.swift',
     '                    if c.state == held, c.scopes.isEmpty { continue }', '                    if false, c.scopes.isEmpty { continue }'),
    ('M43 turn end releases claims while its jobs still run (A2)', 'stage3', T + 'Services/FileClaims.swift',
     '            if jobs.isEmpty, let ctx = MultiAssistant.context() {\n                self.close(scope, ctx)', '            if let ctx = MultiAssistant.context() {\n                self.close(scope, ctx)'),
    ('M44 a failed edit keeps its new reservation as held', 'stage3', T + 'Services/FileClaims.swift',
     '                } else if c.wasHeld == true, !kept.isEmpty {', '                } else {'),
    ('M45 another assistant\'s own state is editable (§7.4)', 'stage3', T + 'Services/FileClaims.swift',
     '                for peer in ctx.peers where peer.stateRoots.contains(where: { MultiAssistant.isInside(path, $0) }) {',
     '                for peer in ctx.peers where false && peer.stateRoots.contains(where: { MultiAssistant.isInside(path, $0) }) {'),
    ('M46 the ambient tail lists idle assistants (A2)', 'stage3', T + 'Services/AssistantBoard.swift',
     'now.timeIntervalSince($0.lastActiveAt) <= BoardEntry.activeWindow &&', 'now.timeIntervalSince($0.lastActiveAt) <= BoardEntry.hideAfterIdle &&'),
    ('M47 the board-only tail carries the jobs data note', 'stage3', T + 'Services/AmbientStatus.swift',
     '        if !bash.isEmpty || !subagents.isEmpty { lines.append(dataNote) }', '        lines.append(dataNote)'),
    ('M48 the tripwire never compares', 'stage3', T + 'Services/FileClaims.swift',
     '        snapshot.files.filter { !excluding.contains($0.owned.path) && stamp($0.owned.path) != $0.stamp }.map(\\.owned)',
     '        snapshot.files.filter { _ in false }.map(\\.owned)'),
    ('M49 the tripwire does not tell the claim owner', 'stage3', T + 'Services/FileClaims.swift',
     '        for c in changed { Self.notifyOwner(ctx, c) }', '        for _ in changed {}'),
    ('M50 heads-ups repeat within a turn', 'stage3', T + 'Services/FileClaims.swift',
     '        return announced.insert(key).inserted', '        _ = announced.insert(key); return true'),
    ('M51 the executor ignores a claim refusal', 'stage3e2e', T + 'Services/ToolExecutor.swift',
     '            return ToolResultMessage(toolCallId: call.id, content: MultiAssistantHooks.refusalContent(message))',
     '            _ = message'),
    ('M52 heads-ups for idle assistants', 'stage3', T + 'Services/MultiAssistantHooks.swift',
     '        let states = all.filter(\\.active)', '        let states = all'),
    ('M53 the board tool is listed with one assistant', 'stage3', T + 'Models/ToolModels.swift',
     '        let boardTools: [ToolDefinition] = MultiAssistant.context() != nil ? [board] : []', '        let boardTools: [ToolDefinition] = [board]'),
    ('M54 the coordinating assistant parks before the others (S2-12)', 'stage3e2e', T + 'Services/ConversationManager+UpgradeBarrier.swift',
     '            if detachedCoordinator, !Self.othersParked(barrier, lease: lease, paths: paths) { return }', '            _ = detachedCoordinator'),
    ('M55 /upgrade cancel is ignored by the coordinator (S2-12)', 'stage3', T + 'CLI/UpgradeCoordinator.swift',
     '            if settings.cancelRequested() {', '            if false {'),
    ('M56 integrate moves a branch that is checked out elsewhere', 'stage3e2e', T + 'CLI/WorktreeCommand.swift',
     '                    if checkedOut.isEmpty {', '                    if true {'),
    ('M57 doctor ignores stale reservations', 'stage3', T + 'CLI/DoctorCommand.swift',
     'now.timeIntervalSince($0.reservedAt) > 600', 'now.timeIntervalSince($0.reservedAt) > 6_000_000'),
    ('M58 a board entry naming another profile is trusted', 'stage3', T + 'Services/AssistantBoard.swift',
     '            if let e = entry, e.profile != peer.profile { entry = nil }', '            _ = entry'),
    # Codex stage-3 round 1 (each restores the round-1 behaviour).
    ('M59 claim paths skip padded paths (S3-1)', 'stage3', T + 'Services/MultiAssistantHooks.swift',
     '        return Array(Set(raw.filter { $0.hasPrefix("/") }.map(MultiAssistant.canonical))).sorted()',
     '        return Array(Set(ProjectInstructionsTracker.touchedPaths(toolName: toolName, argumentsJSON: argumentsJSON).map(MultiAssistant.canonical))).sorted()'),
    ('M60 a late settlement keeps closed scopes (S3-2)', 'stage3', T + 'Services/FileClaims.swift',
     '                    c.scopes = Array(kept.union(Set(scopes).intersection(openNow))).sorted()',
     '                    c.scopes = Array(Set(c.scopes).union(scopes)).sorted()'),
    ('M61 a failed checkout listing counts as not checked out (S3-3)', 'stage3e2e', T + 'CLI/WorktreeCommand.swift',
     '                    guard list.ok, list.out.hasPrefix("worktree ") else {', '                    guard true else {'),
    ('M62 every pending notice is acknowledged though only eight were shown (S3-4)', 'stage3', T + 'Services/AssistantBoard.swift',
     '            if markShown { BoardNotices.markShown(shown.map(\\.id)) }', '            if markShown { BoardNotices.markShown(notices.map(\\.id)) }'),
    ('M63 the tripwire caps all peers at 2,000 files (S3-5)', 'stage3', T + 'Services/FileClaims.swift',
     '        return Snapshot(files: owned.map { ($0, stamp($0.path)) }, jobsBefore: jobs)',
     '        return Snapshot(files: owned.prefix(2000).map { ($0, stamp($0.path)) }, jobsBefore: jobs)'),
    ('M64 early cancellation lost before placement (S3-6, final decision covered by HB213)', 'stage3', [
        (T + 'CLI/UpgradeCoordinator.swift',
         '            // Checked before readiness is accepted (S3-6).\n            if settings.cancelRequested() {',
         '            // Checked before readiness is accepted (S3-6).\n            if !busy.isEmpty, settings.cancelRequested() {'),
        (T + 'CLI/UpgradeCoordinator.swift',
         '        if settings.cancelRequested() { return cancel("cancelled by the user before anything was installed", ordinary: .cancelled) }\n        // 7–8.',
         '        // 7–8.'),
     ]),
    ('M65 a terminal/app /upgrade returns before its result (S3-7)', 'stage3e2e', T + 'Services/ConversationManager+ControlCommands.swift',
     '        if Self.commandCapture != nil {\n            upgradeHandlerAwaiting = true', '        if false {\n            upgradeHandlerAwaiting = true'),
    ('M66 the recorded-worktree heads-up needs an active board entry (§7.2)', 'stage3', T + 'Services/MultiAssistantHooks.swift',
     '        for s in all where !s.active {', '        for s in all where false {'),
    # Codex stage-3 round 2 (each restores the round-2 behaviour).
    ('M67 the path lock is released before a delayed settlement is recorded (S3-R2-2)', 'stage3', T + 'Services/MultiAssistantHooks.swift',
     '            settleWithRetry(ctx, opId: opId, changed: changed, scopes: scopes, unlocking: pending.locked)',
     '            settleWithRetry(ctx, opId: opId, changed: changed, scopes: scopes); ClaimPathLocks.shared.release(pending.locked)'),
    ('M68 a reservation takes over another unsettled operation (S3-R2-2)', 'stage3', T + 'Services/FileClaims.swift',
     '                if let c = doc.claims.first(where: { $0.path == path }), c.state == reserved, c.opId != opId {',
     '                if let c = doc.claims.first(where: { $0.path == path }), c.state == "-", c.opId != opId {'),
    ('M69 an out-of-turn edit inherits only the open scopes (S3-R2-3)', 'stage3', T + 'Services/FileClaims.swift',
     '        if inTurn { return openScopes().sorted() }',
     '        if inTurn || !openScopes().isEmpty { return openScopes().sorted() }'),
    ('M70 the ticker judges scopes published after its liveness sample (S3-R2-1)', 'stage3', T + 'Services/FileClaims.swift',
     '        let ready = known.filter { pending[$0.key] == $0.value && $0.value.isDisjoint(with: alive) }.map(\\.key)',
     '        let ready = pending.filter { $0.value.isDisjoint(with: alive) }.map(\\.key)'),
    ('M71 the tripwire settles watches added after the sample (S3-R2-1)', 'stage3', T + 'Services/FileClaims.swift',
     '        func finished(_ w: Watch) -> Bool { known.contains(w.id) && w.jobs.isDisjoint(with: alive) }',
     '        func finished(_ w: Watch) -> Bool { w.jobs.isDisjoint(with: alive) }'),
    ('M72 a committed terminal/app /upgrade restarts before delivering its reply (S3-R2-4)', 'stage3e2e', T + 'Services/ConversationManager+ControlCommands.swift',
     '            Self.commandCapture?.deliverBeforeExit()\n', ''),
    # Codex stage-3 round 3.
    ('M73 a job being terminated counts as finished (S3-R3-1)', 'stage3', T + 'Services/BashTools.swift',
     '        Set(entries.values.filter { !$0.lifecycleSettled || $0.terminationsInFlight > 0 }.map(\\.id))',
     '        Set(entries.values.filter { $0.status == .running }.map(\\.id))'),
    # Codex stage-3 round 4.
    ('M74 liveness ignores a process-tree termination still in progress (S3-R4-1)', 'stage3', T + 'Services/BashTools.swift',
     '        Set(entries.values.filter { !$0.lifecycleSettled || $0.terminationsInFlight > 0 }.map(\\.id))',
     '        Set(entries.values.filter { !$0.lifecycleSettled }.map(\\.id))'),
    # Codex stage-3 round 5.
    ('M75 retention prunes an entry whose termination is still in flight (S3-R5-1)', 'stage3', T + 'Services/BashTools.swift',
     '            guard e.terminationsInFlight == 0 else { return false }\n', ''),
    ('M76 removeEntry retires an entry whose termination is still in flight (S3-R5-1)', 'stage3', T + 'Services/BashTools.swift',
     '        if e.terminationsInFlight > 0 { e.retireWhenTerminated = true; return }\n', ''),
    ('M77 the wipe drops entries without joining terminations in flight (S3-R5-1)', 'stage3', T + 'Services/BashTools.swift',
     '            if !entries.values.contains(where: live) || Date() >= deadline { break }',
     '            break'),
    # Codex stage-3 round 6.
    ('M78 the wipe does not signal a /stop batch it has not reached (S3-R6-1)', 'stage3', T + 'Services/BashTools.swift',
     '        // stamped but not reached yet (terminateAll selects those too).\n        await terminateAll()\n',
     '        // stamped but not reached yet (terminateAll selects those too).\n'),
    ('M79 terminateAll skips pre-stamped trees still terminating (S3-R6-1)', 'stage3', T + 'Services/BashTools.swift',
     '            $0.status == .running || ($0.terminationsInFlight > 0 && $0.process.isRunning)',
     '            $0.status == .running'),
    ('M80 the wipe retires live entries when its join limit expires (S3-R6-1)', 'stage3', T + 'Services/BashTools.swift',
     '            if live(e) { retained += 1; continue }\n', ''),
    # Codex stage-3 rounds 7 and 9 (M81, M82, M84) are retired: the
    # wipe-refusal rule (owner decision 2026-10-29, M85–M94) refuses before
    # the claims step whenever a scope is open, so mutating that step's own
    # guard is no longer observable (the guard stays as a belt).
    # Codex stage-3 round 8.
    ('M83 the wipe ignores a turn whose end-of-turn sample is in progress (S3-R8-1)', 'stage3e2e', T + 'Services/FileClaims.swift',
     '    var hasOpenScopes: Bool { !openScopes().isEmpty }',
     '    var hasOpenScopes: Bool { lock.lock(); defer { lock.unlock() }; return !pending.isEmpty }'),
    # Owner decision 2026-10-29: the wipe / Mind import refuse while work runs.
    ('M85 the wipe has no refusal before it cancels work (owner 2026-10-29)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     '        if let why = await multiAssistantBusyRefusal() {\n            return ["ABORTED: " + why]\n        }\n',
     ''),
    ('M86 the wipe does not re-check at the destructive step (owner 2026-10-29)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     '        if let why = await multiAssistantBusyRefusal() {\n            await restartEmailPollingAfterAbortedWipe()\n            return ["ABORTED: " + why]\n        }\n',
     ''),
    ('M87 the refusal ignores background commands (owner 2026-10-29)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     '            let bash = await BackgroundProcessRegistry.shared.unsettledEntryIds()\n',
     '            let bash = Set<String>()\n'),
    ('M88 the refusal ignores live subagents (owner 2026-10-29)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     '            let agents = await SubagentBackgroundRegistry.shared.liveRunIds()\n',
     '            let agents = Set<String>()\n'),
    ('M89 the refusal ignores open claim scopes (owner 2026-10-29)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     '                if !ClaimScopes.shared.hasOpenScopes { return nil }\n',
     '                return nil\n'),
    ('M90 a Mind import does not refuse while work runs (owner 2026-10-29)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     '        // subagent is cancelled (owner decision 2026-10-29).\n        if let why = await multiAssistantBusyRefusal(outcome: ("", "")) { return why }\n',
     '        // subagent is cancelled (owner decision 2026-10-29).\n'),
    ('M91 the pre-rule behaviour: no refusal anywhere (owner 2026-10-29)', 'stage3e2e', [
        (T + 'Services/ConversationManager+Persistence.swift', '        if let why = await multiAssistantBusyRefusal() {\n            return ["ABORTED: " + why]\n        }\n', ''),
        (T + 'Services/ConversationManager+Persistence.swift', '        if let why = await multiAssistantBusyRefusal() {\n            await restartEmailPollingAfterAbortedWipe()\n            return ["ABORTED: " + why]\n        }\n', ''),
        (T + 'Services/ConversationManager+Persistence.swift', '        // subagent is cancelled (owner decision 2026-10-29).\n        if let why = await multiAssistantBusyRefusal(outcome: ("", "")) { return why }\n', '        // subagent is cancelled (owner decision 2026-10-29).\n'),
        (T + 'Services/ConversationManager+Persistence.swift', '        // import\'s point of no return.\n        if let why = await multiAssistantBusyRefusal(outcome: ("", "")) { return why }\n', '        // import\'s point of no return.\n'),
    ]),
    # Codex stage-3 round 10 (S3-R10-1): input admitted before the gate.
    ('M92 the refusal does not wait for input admitted before the gate (S3-R10-1)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     '            let busyIngress = browserSettingsPollIngress > ownPoll || browserSettingsAppIngress > 0 || browserSettingsCommandIngress > ownCommand\n',
     '            let busyIngress = false\n'),
    ('M93 the wipe counts its own Telegram poll tick as admitted input (S3-R10-1)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     '        let ownPoll = Self.commandCapture == nil ? min(1, browserSettingsPollIngress) : 0\n',
     '        let ownPoll = 0\n'),
    ('M94 a turn started by admitted input is not refused (S3-R10-1)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     '        if isTurnActive || activeProcessingTask != nil {',
     '        if false {'),
    # Codex stage-3 round 11 (S3-R11-1): startup in progress.
    ('M95 the refusal ignores a startup still in progress (S3-R11-1)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     '        if isStartingPolling && !startupHeldByRestoreGate {', '        if false {'),
    ('M96 a startup begun under the restore gate recovers at once (S3-R11-1)', 'stage3e2e', T + 'Services/ConversationManager+Inbound.swift',
     '        while isRestoringMind && Self.multiAssistantGateApplies {\n            Self.startupRecoveryWaitsForTesting += 1',
     '        while false {\n            Self.startupRecoveryWaitsForTesting += 1'),
    ('M97 a turn body runs under the restore gate (S3-R11-1 audit)', 'stage3e2e', T + 'Services/ConversationManager+MidTurn.swift',
     '        while isRestoringMind && Self.multiAssistantGateApplies && !Task.isCancelled {', '        while false {'),
    # The intake stop (owner decision 2026-10-29; Codex stage-3 S3-R12-1).
    ('M98 a startup begun under the restore gate runs configure() at once (S3-R12-1)', 'stage3e2e', T + 'Services/ConversationManager+Inbound.swift',
     '        if isRestoringMind && Self.multiAssistantGateApplies {\n            startupHeldByRestoreGate = true',
     '        if false {\n            startupHeldByRestoreGate = true'),
    ('M99 the archive clear does not wait for the chunk writer (S3-R12-1, storage)', 'stage3e2e', T + 'Services/ConversationArchiveService.swift',
     '        await acquireChunkWriter()\n        defer { releaseChunkWriter() }\n        // Delete all chunk files\n',
     '        // Delete all chunk files\n'),
    ('M100 the refusal ignores memory maintenance begun under the gate (intake stop)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     '        if archiveRecoveryTask != nil || !maintenanceActivities.isEmpty {\n            return Self.busyMessage("memory maintenance", outcome: outcome)',
     '        if false {\n            return Self.busyMessage("memory maintenance", outcome: outcome)'),
    ('M101 a startup held at the gate counts as starting up (intake stop)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     '        if isStartingPolling && !startupHeldByRestoreGate {', '        if isStartingPolling {'),
    ('M102 archive recovery starts under the restore gate (intake stop)', 'stage3e2e', T + 'Services/ConversationManager+Inbound.swift',
     '        if isRestoringMind && Self.multiAssistantGateApplies {\n            archiveRecoveryDeferredByRestoreGate = true',
     '        if false {\n            archiveRecoveryDeferredByRestoreGate = true'),
    ('M104 a turn held while the history was replaced still runs (intake stop)', 'stage3e2e', T + 'Services/ConversationManager+MidTurn.swift',
     '        if droppedAfterReplacement { return }\n', ''),
    # Codex stage-3 round 13 (S3-R13-1): commands under the gate.
    ('M105 commands are not refused under the restore gate (S3-R13-1)', 'stage3e2e', T + 'Services/ConversationManager+ControlCommands.swift',
     '        if isRestoringMind, isCommand, !Self.commandsDuringMemoryReplacement.contains(token),',
     '        if false, isCommand, !Self.commandsDuringMemoryReplacement.contains(token),'),
    ('M106 the busy check does not wait for a command admitted before the gate (S3-R13-1)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     ' || browserSettingsAppIngress > 0 || browserSettingsCommandIngress > ownCommand\n', ' || browserSettingsAppIngress > 0\n'),
    ('M107 the wipe waits for its own command handler (S3-R13-1)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     '        let ownCommand = memoryReplacementOwnsCommand ? 1 : 0\n', '        let ownCommand = 0\n'),
    # Codex stage-3 round 14 (S3-R14-1/R14-2).
    ('M108 the wipe does not take the cross-process replacement lock (S3-R14-1)', 'stage3e2e', T + 'Services/ConversationManager+Persistence.swift',
     '            case .acquired(let lock): memoryReplacementLock = lock; return true\n            case .busy: return false\n',
     '            case .acquired(let lock): lock.release(); return true\n            case .busy: return true\n'),
    ('M109 setup-api apply ignores a memory replacement in progress (S3-R14-1)', 'stage3e2e', T + 'CLI/SetupAPICommand.swift',
     '            if verb == "apply" || verb == "subscription" || verb == "telegram-remove" {', '            if false {'),
    ('M110 an admitted Stop is not counted (S3-R14-2)', 'stage3e2e', T + 'Services/ConversationManager+Channels.swift',
     '        browserSettingsCommandIngress += 1\n        defer { browserSettingsCommandIngress -= 1 }\n        await stopActiveExecution(notify: Self.appChannelAddress)',
     '        await stopActiveExecution(notify: Self.appChannelAddress)'),
    ('M111 the setup wizard ignores a memory replacement (S3-R15-1)', 'stage3e2e', T + 'CLI/SetupWizard.swift',
     '        case .admitted(let lock): lock.release()\n        case .busy:\n            print("✖ " + MemoryReplacementLock.busyMessage)\n            throw ExitCode(75)\n',
     '        case .admitted(let lock): lock.release()\n        case .busy:\n            break\n'),
    ('M112 a standalone writer is admitted without the lock while the data root is absent (S3-R16-1)', 'stage3e2e', T + 'Services/MemoryReplacementLock.swift',
     '        do { try PrivateStorage.ensureDirectory(StoragePaths.dataRoot) }\n',
     '        if !FileManager.default.fileExists(atPath: StoragePaths.dataRoot.path), case .acquired(let l) = ProfileFileLock.take(FileManager.default.temporaryDirectory.appendingPathComponent("m112-\\(UUID().uuidString).lock")) { return .admitted(l) }\n        do { try PrivateStorage.ensureDirectory(StoragePaths.dataRoot) }\n'),
    # The round-12 head's behaviour (all three intake-stop fixes removed,
    # test seams kept): Codex's sequence must fail.
    ('M103 the round-12 head: no startup hold, no clear serialization, no deferral (S3-R12-1)', 'stage3e2e', [
        (T + 'Services/ConversationManager+Inbound.swift', '        if isRestoringMind && Self.multiAssistantGateApplies {\n            startupHeldByRestoreGate = true',
         '        if false {\n            startupHeldByRestoreGate = true'),
        (T + 'Services/ConversationArchiveService.swift', '        await acquireChunkWriter()\n        defer { releaseChunkWriter() }\n        // Delete all chunk files\n',
         '        // Delete all chunk files\n'),
        (T + 'Services/ConversationManager+Inbound.swift', '        if isRestoringMind && Self.multiAssistantGateApplies {\n            archiveRecoveryDeferredByRestoreGate = true',
         '        if false {\n            archiveRecoveryDeferredByRestoreGate = true'),
    ]),
    # Stage 4 (MULTI_ASSISTANT_PLAN §28, §28.6): Assistants page, one name, managed bots.
    ("M113 a created bot from someone other than the paired owner is accepted", "s4:units", T + "Services/ManagedBots.swift",
     "        guard let ownerId, event.senderId == ownerId else { return .ignore(\"not sent by the paired owner\") }",
     "        guard let ownerId else { return .ignore(\"not sent by the paired owner\") }"),
    ("M114 an expired /newassistant request still accepts a bot", "s4:units", T + "Services/ManagedBots.swift",
     "        p.phase == .claimed || now.timeIntervalSince(p.createdAt) < pendingTTL",
     "        p.phase == .claimed || true"),
    ("M115 a bot that already is an assistant is taken again", "s4:units", T + "Services/ManagedBots.swift",
     "        if known.bots[String(event.botId)] != nil { return .ignore(\"this bot is already an assistant\") }",
     "        _ = known"),
    ("M116 any unknown bot of the owner is claimed without confirmation", "s4:managed", T + "Services/ManagedBots.swift",
     "            if let u = event.botUsername, u.lowercased() == pending.suggestedUsername.lowercased() { return .claim }\n            return .askConfirmation",
     "            return .claim"),
    ("M117 a claim that can't be saved is acknowledged anyway", "s4:gates", T + "Services/ConversationManager+ManagedBots.swift",
     "            managedBotRetries.append(.created(event))\n            inboundDurabilityFailure = true\n",
     "            managedBotRetries.append(.created(event))\n"),
    ("M118 the assistant is activated before its settings and bot are written", "s4:create", T + "CLI/AssistantControl.swift",
     "        do {\n            if let hook = afterProvisionalForTesting { try await hook(r.profile) }",
     "        try? pending.activate(autostart: autostart)\n        do {\n            if let hook = afterProvisionalForTesting { try await hook(r.profile) }"),
    ("M119 a provisional assistant admits any member", "s4:create", T + "CLI/MemberEntry.swift",
     "            guard record.state == \"active\" || provisioningAdmits(record, role: role) else {",
     "            guard record.state == \"active\" || record.state == \"adding\" else {"),
    ("M120 a creation in progress is not counted by the wipe/import check", "s4:gates", T + "Services/ConversationManager+Persistence.swift",
     "        if managedBotCreationTask != nil || managedBotCreationOwed {\n            return Self.busyMessage(\"a new assistant being created\", outcome: outcome)",
     "        if managedBotCreationTask != nil && false {\n            return Self.busyMessage(\"a new assistant being created\", outcome: outcome)"),
    ("M121 a creation starts while the restore gate is up", "s4:gates", T + "Services/ConversationManager+ManagedBots.swift",
     "        guard !isRestoringMind, !admissionPaused, !browserSettingsMutation else { return false }",
     "        guard !admissionPaused, !browserSettingsMutation else { return false }"),
    ("M122 two assistants may share a name", "s4:name", T + "Services/MachineDirectory+Edit.swift",
     "                if Registry.displayNameTaken(name, in: doc, excluding: profile) {\n                    throw AssistantName.Refusal(AssistantName.takenMessage(name))\n                }\n                doc.records[index].displayName = name\n",
     "                doc.records[index].displayName = name\n"),
    ("M123 an offline rename ignores a running assistant", "s4:name", T + "Services/MachineDirectory+Edit.swift",
     "            if !solo, name != nil, mode == .offline {",
     "            if !solo, name != nil, mode == .offline, false {"),
    ("M124 Start does not re-arm a stopped supervisor child", "s4:supervisor", T + "CLI/Supervisor.swift",
     "            if (r.startRevision ?? 0) > child.revision, child.process == nil {",
     "            if (r.startRevision ?? 0) > child.revision, child.process == nil, false {"),
    ("M125 rotation does not re-establish the cursor under the new token", "s4:rotation", T + "Services/ConversationManager+ManagedBots.swift",
     "            try TelegramBotService.writeOffsetState(forToken: newToken, lastUpdateId: intent.lastUpdateId, lastUpdateAt: intent.lastUpdateAt)",
     "            _ = intent"),
    ("M126 a lost replace answer is retried with a second revocation", "s4:rotation", T + "Services/ConversationManager+ManagedBots.swift",
     "                do { newToken = try await Task.detached(operation: { try ManagedBotRotation.run(.current, botId: botId, profile: profile) }).value; break }",
     "                do { newToken = try await Task.detached(operation: { try ManagedBotRotation.run(.replace, botId: botId, profile: profile) }).value; break }"),
    ("M127 the Assistants page acts while a wipe/import holds the gate", "s4:menu", T + "CLI/Menu/MenuAssistants.swift",
     "        guard !env.assistants.restoreGateUp() else { return (false, assistantGateMessage) }",
     "        _ = assistantGateMessage"),
    ("M128 the default-side child grants a bot to any assistant", "s4:rotation", T + "CLI/ManagedBotCommands.swift",
     "        guard let entry = known.bots[String(botId)], entry.profile == profile else { return .refused(\"not_known\") }",
     "        guard let entry = known.bots[String(botId)] else { return .refused(\"not_known\") }"),
    ("M129 /newassistant is hidden again with one assistant", "s4:invariance", T + "Services/ConversationManager+ControlCommands.swift",
     "            await handleNewAssistantCommand(argument: newAssistantCommandArgument(from: text))",
     "            guard CoordinationMode.active else { return false }\n            await handleNewAssistantCommand(argument: newAssistantCommandArgument(from: text))"),
    # Stage 4, Codex implementation round 1 (S4-R1-1 … S4-R1-7).
    ("M130 the durability stall acknowledges an unsaved managed claim", "s4:gates", T + "Services/ConversationManager+ControlCommands.swift",
     "           persistPendingInboundBuffers(), remarkActiveTurnIfNeeded(), retryManagedBotWrites() {",
     "           persistPendingInboundBuffers(), remarkActiveTurnIfNeeded() {"),
    ("M131 completion retires the claim even when the bot record wasn't saved", "s4:gates", T + "Services/ConversationManager+ManagedBots.swift",
     "        do { try ManagedBots.saveKnown(known) } catch {",
     "        do { _ = try? ManagedBots.saveKnown(known); try ManagedBots.updatePending(requestId: pending.requestId) { $0 = nil } } catch {"),
    ("M132 a claimed request expires after a day", "s4:gates", [
        (T + "Services/ManagedBots.swift", "        p.phase == .claimed || now.timeIntervalSince(p.createdAt) < pendingTTL",
         "        now.timeIntervalSince(p.createdAt) < (p.phase == .claimed ? 24 * 3600 : pendingTTL)"),
        (T + "Services/ConversationManager+ManagedBots.swift", "              pending.failed != true else { return false }\n        // (Codex Part B R3)",
         "              pending.failed != true, ManagedBots.isLive(pending, now: Date()) else { return false }\n        // (Codex Part B R3)")]),
    ("M133 a live menu Add is not admitted by the running assistant", "s4:menu", T + "CLI/Menu/MenuAssistants.swift",
     "        guard await env.assistants.admit() else { return (false, assistantGateMessage) }\n        do {\n",
     "        _ = assistantGateMessage\n        do {\n"),
    ("M134 a failed activation gives up its rollback", "s4:create", T + "CLI/ProfilesCommand.swift",
     "                      let r = landed.record(name), r.state == \"active\", r.generation == generation else { throw error }",
     "                      let r = landed.record(name), r.state == \"active\", r.generation == generation else { release(); throw error }"),
    ("M135 a lost confirmation question can't be shown again", "s4:gates", T + "Services/ConversationManager+ManagedBots.swift",
     "                if pending.phase == .confirm { await sendManagedConfirmation(pending) }\n",
     "\n"),
    ("M136 underscores inside a bot's @user_name are stripped", "s4:gates", T + "Services/TelegramBotService.swift",
     "replacingRegexMatches(of: #\"(?<![A-Za-z0-9])_([^_\\n]+)_(?![A-Za-z0-9])\"#, with: \"$1\")",
     "replacingRegexMatches(of: #\"_([^_\\n]+)_\"#, with: \"$1\")"),
    # Stage 4, Codex implementation round 2 (S4-R2-1, S4-R2-2).
    ("M137 registration polls the stored token while a token change waits to be saved", "s4:rotation", T + "Services/ConversationManager+Channels.swift",
     "        if telegramConfigured, managedRotationHold {",
     "        if telegramConfigured, managedRotationHold, false {"),
    ("M138 an unsaved new token is used in memory instead of holding Telegram", "s4:rotation", T + "Services/ConversationManager+ManagedBots.swift",
     "            return await enterRotationHold(reason: \"the token could not be saved (\\(error.localizedDescription))\", newToken: newToken, owner: owner)",
     "            await telegramService.rebindSameBot(token: newToken)\n            return \"⚠️ using it until restart\""),
    # Stage 4, Codex implementation round 3 (S4-R3-1 … S4-R3-3).
    ("M139 the hold warning goes to the registered chat (nil at startup) instead of the stored pairing", "s4:rotation", T + "Services/ConversationManager+ManagedBots.swift",
     "        let owner = Int64((KeychainHelper.load(key: KeychainHelper.telegramChatIdKey) ?? \"\").trimmingCharacters(in: .whitespaces))",
     "        let owner = pairedChatId.map(Int64.init)"),
    ("M140 a refusal before any remote change is treated as an uncertain outcome", "s4:rotation", T + "Services/ConversationManager+ManagedBots.swift",
     "            catch let failure as ManagedBotRotation.Failure where failure.definitive {",
     "            catch let failure as ManagedBotRotation.Failure where failure.definitive && false {"),
    ("M141 a stored token that still works does not end the recovery", "s4:rotation", T + "Services/ConversationManager+ManagedBots.swift",
     "            case .valid:\n                try? ManagedBots.saveRotation(nil)",
     "            case .valid:\n                if recovering { return await enterRotationHold(reason: reason, newToken: nil, owner: owner) }\n                try? ManagedBots.saveRotation(nil)"),
    ("M142 a switch to another bot leaves the old bot's hold latched", "s4:rotation", T + "Services/ConversationManager+ControlCommands.swift",
     "        if managedRotationHold || ManagedBots.loadRotation() != nil {",
     "        if false {"),
    # Step 0 (live, 2026-10-29): the invitation is the t.me/newbot deep link.
    ("M143 the create link does not carry the request's suggested username", "s4:managed", T + "Services/ConversationManager+ManagedBots.swift",
     "                                                        suggestedUsername: request.suggestedUsername, suggestedName: name)",
     "                                                        suggestedUsername: \"\", suggestedName: name)"),
    # Release fixes (2026-10-29): Python base selection, python3.X-venv, Linux start.
    # Sections "rt:<name>" run `__private-runtime-selftest --only <name>`,
    # "qs:<name>" run `__quicksetup-selftest --only <name>`.
    ("M144 interpreters newer than the lock's 3.14 are accepted", "rt:python", T + "Services/PythonRuntime.swift",
     "            if m > maxMinor {", "            if m > 99 {"),
    ("M145 the first supported interpreter wins instead of the newest", "rt:python", T + "Services/PythonRuntime.swift",
     "        if let chosen = sticky ?? best(supported),", "        if let chosen = sticky ?? supported.first?.0,"),
    ("M146 the recorded base is kept although its version changed", "rt:python", T + "Services/PythonRuntime.swift",
     "supported.first { $0.0.path == r.path && $0.0.version == r.version }", "supported.first { $0.0.path == r.path }"),
    ("M147 only-too-new pythons get the generic hint", "rt:python", T + "Services/PythonRuntime.swift",
     "        if let newer = s.newestUnsupported, s.missingVenv == nil {", "        if let newer = s.newestUnsupported, s.missingVenv == nil, newer.isEmpty {"),
    ("M148 a missing python3.X-venv is never installed (old: hint only)", "rt:python", T + "Services/PythonRuntime.swift",
     "           let pkg = venvPackage(for: missing), canInstallVenvInteractively() {", "           let pkg = venvPackage(for: missing), canInstallVenvInteractively(), pkg.isEmpty {"),
    ("M149 startup installs system packages too", "rt:python", T + "Services/PythonRuntime.swift",
     "        if selection.base == nil, trigger == .install, let missing = selection.missingVenv,",
     "        if selection.base == nil, let missing = selection.missingVenv,"),
    ("M150 apt is used for interpreters outside the system prefix", "rt:python", T + "Services/PythonRuntime.swift",
     "        guard base.resolved.hasPrefix(systemPrefix + \"/\") else { return nil }", "        _ = systemPrefix"),
    ("M151 the hello is checked once (old behaviour: healthy starts rolled back)", "qs:17.", T + "Services/QuickSetupEvidence.swift",
     "            if p.now() >= deadline { return .timedOut }", "            return .timedOut"),
    ("M152 a unit that fails while starting is waited on for the full timeout", "qs:17.", T + "Services/QuickSetupEvidence.swift",
     "            if state != \"active\" { return .unitStopped(state.isEmpty ? \"unknown\" : state) }",
     "            if state == \"-\" { return .unitStopped(state.isEmpty ? \"unknown\" : state) }"),
    ("M153 a restart while waiting for the hello is ignored", "qs:17.", T + "Services/QuickSetupEvidence.swift",
     "            if marker != baseline { return .restarted(marker) }", "            _ = marker"),
    # 0.2.65 release: the S3-R5-1 fixtures retry a missed receipt-during-grace
    # ordering (up to 5 attempts). A kill with no grace never offers that
    # window: the fixture must still FAIL after its last attempt, never pass.
    ("M155 kill() terminates with no grace (fixture ordering can never be reached)", "stage3", T + "Services/BashTools.swift",
     "        e.terminationCause = .userKill\n        e.terminationsInFlight += 1\n        await ProcessTree.terminate(e.process, graceNanos: 300_000_000)",
     "        e.terminationCause = .userKill\n        e.terminationsInFlight += 1\n        await ProcessTree.terminate(e.process, graceNanos: 0)"),
    # 2026-10-31 restart argv (UPGRADE_TERMINAL_COORDINATOR_EXIT): a chat
    # promoted from the menu / quick setup restarts as `chat`; a participant
    # that never restarted is recorded and surfaced.
    ("M156 the menu/quick-setup promotion keeps the original restart argv", "restartargv", T + "CLI/MemberEntry.swift",
     "        RestartArgv.switchToChat()\n", ""),
    ("M157 restartNow execs the original argv", "restartargv", T + "CLI/UpgradeService.swift",
     "        let restartArguments = RestartArgv.current\n", "        let restartArguments = CommandLine.arguments\n"),
    ("M158 reexecIfOlder execs the original argv", "restartargv", T + "CLI/UpgradeBarrier.swift",
     "exec(rec.executable, RestartArgv.current)", "exec(rec.executable, CommandLine.arguments)"),
    ("M159 the chat restart argv drops --profile", "restartargv", T + "CLI/RestartArgv.swift",
     "                out += [first, rest[1]]", "                _ = first"),
    ("M160 ordinary restarts no longer exec their own argv", "restartargv", T + "CLI/RestartArgv.swift",
     "    static var current: [String] { override ?? CommandLine.arguments }",
     "    static var current: [String] { override ?? chatArguments(from: CommandLine.arguments) }"),
    ("M161 closure stays silent about a participant that never restarted", "restartargv", T + "CLI/UpgradeCoordinator.swift",
     "            if !notRestarted.contains(p.profile) { notRestarted.append(p.profile) }", "            _ = p"),
    ("M162 no grace period before reporting", "restartargv", T + "CLI/UpgradeBarrier+NotRestarted.swift",
     "              let closedAt = barrier.closedAt, now.timeIntervalSince(closedAt) >= grace else { return [] }",
     "              barrier.closedAt != nil else { return [] }"),
    ("M163 a running assistant is still reported", "restartargv", T + "CLI/UpgradeBarrier+NotRestarted.swift",
     "        return list.filter { !running($0) }", "        return list"),
    ("M164 a slow real restart is told it never restarted", "restartargv", T + "CLI/UpgradeBarrier+NotRestarted.swift",
     "        return restartedFromBarrier == barrier.id ? nil : barrier", "        return barrier"),
    ("M166 the re-executed image does not ack `restarted` for its old lease", "restartargv", T + "CLI/MemberEntry.swift",
     "        acknowledgeReexecFromBarrier(role: role)\n", ""),
    ("M167 reexecIfOlder does not carry the barrier across the exec", "restartargv", T + "CLI/UpgradeBarrier.swift",
     "            setenv(reexecFromKey, \"\\(barrier.id) \\(lease.uuid)\", 1)", "            _ = barrier"),
    ("M165 the other assistants' notice repeats", "restartargv", T + "CLI/UpgradeBarrier+NotRestarted.swift",
     "        handledBarrier = barrier.id\n", ""),
    # Several assistants (2026-12-24): a busy lock is neither "gone" nor a
    # crash, the runner follows an update, and a change is told as it is.
    ("M168 a busy worker ledger counts as a crash of the assistant", "ordinary-worker-locks", T + "CLI/Supervisor.swift",
     "                if Self.passing(error) { return (error as? EnrollmentWait) == .updating ? \"an update is running\" : \"its files are still in use\" }\n", ""),
    ("M169 a delete takes a busy worker ledger for a worker that is gone", "ordinary-worker-locks", T + "CLI/AssistantLifecycle+Delete.swift",
     "        let lock = try ExtrasRunner.lockWorkers(dir, wait: 1, shared: true)\n",
     "        guard let lock = try? ExtrasRunner.lockWorkers(dir, wait: 1, shared: true) else { return true }\n"),
    ("M170 a list of phones that another process is using counts as unreadable", "s4:phone-list", T + "Services/PhoneLink/PhoneMembership.swift",
     "        guard var record = try self.record(), try belongs(record),\n",
     "        let held = try File.lock(lockURL)\n        defer { held.release() }\n        guard var record = try self.record(), try belongs(record),\n"),
    ("M171 the runner stops the other assistants when it follows an update", "assistants-upgrade-restart", T + "CLI/Supervisor.swift",
     "        UpgradeBarrier.reexecIfOlder()\n        unsetenv(ExtrasRunner.launchKey)\n",
     "        stopAll()\n        UpgradeBarrier.reexecIfOlder()\n        unsetenv(ExtrasRunner.launchKey)\n"),
    ("M172 an assistant that was stopped is started again after an update", "assistants-upgrade-restart", T + "CLI/Supervisor.swift",
     "        setenv(Self.stoppedKey, \",\" + stopped.joined(separator: \",\"), 1)\n", "        _ = stopped\n"),
    ("M173 a real start does not open the socket for a new name", "s4:live-rename", T + "CLI/AppChatSocketServer.swift",
     "        self.manager = manager\n        openRenames(manager)\n", "        self.manager = manager\n"),
    ("M174 a refused change is told without its reason", "s4:assistant-lifecycle", T + "CLI/AssistantLifecycle.swift",
     "        if let refusal = error as? Refusal { return refusal.code.ok ? .unavailable : refusal.code }\n",
     "        if error is Refusal { return .unavailable }\n"),
    ("M176 a creation that is still open is told as refused", "s4:host-creation", T + "CLI/AssistantLifecycle.swift",
     "        case .open, .unknown: return false\n", "        case .open: return true\n        case .unknown: return false\n"),
    ("M192 an assistant that is just starting for the first time is told as off", "s4:directory-observations", T + "Services/DirectoryActivity.swift",
     "return try neverRan(owner, instance) ? .off : .unknown }", "return .off }"),
    # From Terminal to the Mac app and back (2026-12-24).
    ("M177 what a runner from Terminal left behind blocks the Mac app for good", "supervisor", T + "CLI/ExtrasOwnership.swift",
     "        let slots = slots.filter {\n            ($0.value.ticket.scope == launch.scope && $0.value.ticket.matches(doc))"
     " || $0.value.worker?.gone == false\n        }\n", ""),
    # An assistant deleted while the Mac app's runner is on (2026-12-25).
    ("M274 a deleted assistant keeps the others off after a restart", "supervisor", T + "CLI/ExtrasOwnership.swift",
     "($0.value.ticket.scope == launch.scope && $0.value.ticket.matches(doc))", "$0.value.ticket.scope == launch.scope"),
    ("M275 a deleted assistant that still runs is overlooked", "supervisor", T + "CLI/ExtrasOwnership.swift",
     "guard slot.ticket.matches(doc), slot.ticket.mainGeneration == launch.mainGeneration else { return .unknown }",
     "guard slot.ticket.matches(doc), slot.ticket.mainGeneration == launch.mainGeneration else { continue }"),
    ("M276 a late start of a deleted assistant is let in", "ordinary-worker-locks", T + "CLI/ExtrasWorker.swift",
     "let doc = Runner.registry(.live), ticket.matches(doc),\n", "let doc = Runner.registry(.live),\n"),
    ("M178 a move into the Mac app that breaks off leaves nobody running", "supervisor", T + "CLI/Supervisor.swift",
     "if done, leaving, ExtrasRunner.Leave.read(for: extras.endpoint, in: extras.dir) == nil {", "if false {"),
    ("M183 daemon --all never starts a first assistant that is the only one", "s4:supervisor", T + "CLI/Supervisor.swift",
     " ?? [alone]\n", " ?? [AssistantRegistry.newRecord(name: AssistantProfile.defaultName, displayName: \"Bree\")]\n"),
    ("M184 a first assistant that was stopped starts again when the list appears", "s4:supervisor", T + "CLI/Supervisor.swift",
     "            if let first = children[r.name], first.generation == alone.generation { first.generation = r.generation }\n", ""),
    ("M185 daemon --all starts a lone first assistant that is open elsewhere", "s4:supervisor", T + "CLI/Supervisor.swift",
     "                || (r.generation == alone.generation && UnleasedInstances.probe(MachinePaths.defaultDataRoot()) == .held)\n", ""),
    ("M186 daemon --all in a second window cuts off an assistant at work", "supervisor", T + "CLI/Supervisor.swift",
     "            ExtrasRunner.Leave.ask(now: false, paths: settings.registryPaths)\n", "            ExtrasRunner.Leave.ask(now: true, paths: settings.registryPaths)\n"),
    ("M187 the window of daemon --all is closed and the assistants go on without it", "supervisor", T + "CLI/Supervisor.swift",
     "            signal(SIGHUP) { _ in kill(getpid(), SIGTERM) }\n", "            signal(SIGHUP, SIG_DFL)\n"),
    ("M188 a look at the runner's lock is taken for another daemon --all", "supervisor", T + "CLI/Supervisor.swift",
     "            if now - since < 3, !settings.otherWindow(settings.registryPaths) { return nil }\n", ""),
    ("M193 the first key is not made when the settings folder is a link", "s4:main-identity", T + "CLI/MainIdentity.swift",
     "[config, data].map(File.directory)", "[config, data].map(File.inner)"),
    ("M194 the app can't name the data folder by a link to it", "supervisor", T + "CLI/ExtrasAPI.swift",
     "self.root = URL(fileURLWithPath: root).resolvingSymlinksInPath().path", "self.root = root"),
    ("M197 app 0.1.5 may start the first assistant next to somebody who runs every assistant", "supervisor", T + "CLI/ExtrasAdmission.swift",
     "others(runner) == false,", "true,"),
    ("M198 app 0.1.5 may start the first assistant while our own runner makes way for daemon --all", "supervisor", T + "CLI/ExtrasAdmission.swift",
     "Leave.read(for: runner, in: dir) == nil {", "true {"),
    ("M210 the runner repeats what the assistants print", "supervisor", T + "CLI/Supervisor.swift",
     "        if settings.extrasOnly { return }\n", "        if settings.extrasOnly, child.process == nil, child.recovered == nil { return }\n"),
    ("M211 what the runner repeated before the update stays in its log", "supervisor", T + "CLI/AssistantControl.swift",
     "line[name.upperBound...].starts(with: Data(\"· \".utf8)) else { continue }",
     "line[name.upperBound...].starts(with: Data(\"· \".utf8)) else { kept.append(line + [0x0a]); continue }"),
    ("M212 the runner's log grows for ever", "supervisor", T + "CLI/Supervisor.swift",
     "            settings.output = { write($0); AssistantControl.tidySupervisorLog(paths, over: 1 << 20) }\n",
     "            settings.output = { write($0); _ = paths }\n"),
    ("M213 the runner's log keeps the old words when no other assistant is on", "supervisor", T + "CLI/TerminalSession.swift",
     "            AssistantControl.tidySupervisorLog()   // also without other assistants, who may have been deleted\n", ""),
    ("M214 the runner starts with the old words in its log", "supervisor", T + "CLI/Supervisor.swift",
     "        if settings.extrasOnly { AssistantControl.tidySupervisorLog(settings.registryPaths) }\n", ""),
    ("M215 `profiles stop default` turns the first assistant off", "supervisor", T + "CLI/AssistantControl.swift",
     "        guard profile != AssistantProfile.defaultName else {\n            throw ControlError(say(\"The first assistant is stopped",
     "        guard profile != \"-\" else {\n            throw ControlError(say(\"The first assistant is stopped"),
    ("M216 the notice after an update names a button that isn't there", "restartargv", T + "CLI/UpgradeBarrier+NotRestarted.swift",
     "it = \"premi ‘Accendi’ nella", "it = \"premi ‘Avvia’ nella"),
    ("M191 On is lost while an assistant from before the update is still ending", "ordinary-worker-locks", T + "CLI/Supervisor.swift",
     "            if child.recovered?.gone == false { continue }\n", ""),
    # People's own servers and shared keys.
    ("M230 one saved server at a plain address takes every key away", "accounts", T + "Services/ProviderAccounts.swift",
     "!$0.model.isEmpty && !$0.baseURL.isEmpty\n", "!$0.model.isEmpty && (!$0.keyed || ProviderServers.keySafe($0.baseURL))\n"),
    ("M231 a key can be saved for a new plain address", "accounts", T + "Services/ProviderAccounts.swift",
     "            guard !server.keyed || ProviderServers.keySafe(server.baseURL) else { throw Failure(unsafeAddress) }\n", ""),
    ("M232 an assistant that edits its settings file takes a saved key to another address", "accounts", T + "Services/Settings/SettingsAgentEdit.swift",
     "        try ProviderAccounts.checkKeyAddresses(next, from: view.store)\n", ""),
    ("M233 a server that moves is taken away from the other assistants", "accounts", T + "Services/ProviderAccounts.swift",
     "address == SettingsDigest.of(source.baseURL) || key == Self.fingerprint(source) else", "address == SettingsDigest.of(source.baseURL) else"),
    ("M234 a different server under the same id takes over", "accounts", T + "Services/ProviderAccounts.swift",
     "source.keyed == keyed,\n                  address == SettingsDigest.of(source.baseURL) || key == Self.fingerprint(source) else", "source.keyed == keyed else"),
    ("M235 a new key and later a new address look like a different server", "accounts", T + "Utilities/ProviderAccountStorage.swift",
     "            let loses = try next.map { try view.losesServer(in: $0) } ?? false\n", "            let loses = false\n"),
    ("M236 an assistant with its own key can't read any setting once the server moves", "accounts", T + "Services/ProviderAccounts.swift",
     "            if bindings.runtime == .privateOverride, profile == .custom,", "            if bindings.runtime == .disabled, profile == .custom,"),
    ("M237 a key typed on 0.2.86 is dropped for the shared one", "accounts", T + "Services/ProviderAccounts.swift",
     "            case .shared: changed = true\n", "            case .shared: store[key] = main[key]\n"),
    ("M238 a search or voice key typed on 0.2.86 is dropped for the shared one", "accounts", T + "Services/ProviderAccounts+Services.swift",
     "for key in keys where bindings.bootstrap || store[key] == nil { store[key] = main[key] }", "for key in keys { store[key] = main[key] }"),
    ("M239 an assistant loses its server after some time on 0.2.86", "accounts", T + "Services/ProviderAccounts.swift",
     "            raw[pointer] = id\n", "            _ = id\n"),
    ("M240 one damaged file keeps the first assistant from saving", "accounts", T + "Utilities/ProviderAccountStorage.swift",
     "            guard let raw = try? decode(data), let view = try? peer(raw, profile: record.name, main: main) else { continue }\n",
     "            let raw = try decode(data), view = try peer(raw, profile: record.name, main: main)\n"),
    ("M241 a file that can't be read right now counts as gone", "accounts", T + "Utilities/ProviderAccountStorage.swift",
     "            let data = try bytes(root)\n            // A file", "            guard let data = try? bytes(root) else { continue }\n            // A file"),
    ("M243 a new key is refused when another assistant looks something up just then", "accounts", T + "Utilities/ProviderAccountStorage.swift",
     "waitSeconds: max(0, deadline.timeIntervalSinceNow)) {", "waitSeconds: 0) {"),
    ("M244 the iPhone hears of a failure although another assistant was only busy", "accounts", T + "Services/Settings/SettingsWriter.swift",
     ", code: error is ProviderAccounts.Busy ? \"busy\" : nil)", ")"),
    ("M245 our own runner keeps the lock without knowing the first assistant", "supervisor", T + "CLI/ExtrasRunner.swift",
     "            if independent, generation == nil { throw Failure.busy }\n", ""),
    ("M246 a waiting key is lost when another assistant has its settings in hand", "accounts", T + "Services/Settings/SettingsWriter.swift",
     "if error is ProviderAccounts.Busy, pending != nil, phone == nil, forget(attempt) {", "if false {"),
    ("M247 a waiting key stops the first assistant every ten seconds while another one hangs", "accounts", T + "Services/Settings/SettingsWriter.swift",
     "last.tries >= Self.heldUpTries, ", "false, "),
    ("M248 a key that isn't saved drops another waiting change", "accounts", T + "Utilities/KeychainHelper.swift",
     "            let physical = try view.physical(next)\n            try KeychainHelper.guardWrite(before: before, after: next)\n",
     "            try KeychainHelper.guardWrite(before: before, after: next)\n            let physical = try view.physical(next)\n"),
    ("M249 a sign-out that was written is done again", "accounts", T + "Services/Settings/SettingsWriter.swift",
     "                if authWritten { return .partial(\"partly applied: ChatGPT login \\(authNote ?? \"changed\"); settings not saved (\\(error.localizedDescription))\") }\n", ""),
    ("M261 nobody is told what a waiting key waits for", "accounts", T + "Services/Settings/SettingsWriter.swift",
     "attempt: attempt, heldUp: held)", "attempt: attempt)"),
    # A record of an older update beside a program that was installed by hand (2026-12-25).
    ("M262 an older update's record hides that the program was installed by hand", "ordinary-runner", T + "CLI/UpgradeBarrier.swift",
     "isOutdated(record, paths, running: running) { return .absent }", "isOutdated(record, paths, running: running) { return result }"),
    ("M263 the old record counts as none in the middle of an update", "ordinary-runner", T + "CLI/UpgradeBarrier.swift",
     "guard record.sequence > 0, record.sequence < running, case .absent = journal(paths) else { return false }",
     "guard record.sequence > 0, record.sequence < running else { return false }"),
    ("M264 the old record counts as none before the update has ended", "ordinary-runner", T + "CLI/UpgradeBarrier.swift",
     "        return current(paths)?.isActive != true\n    }\n\n", "        return true\n    }\n\n"),
    ("M265 a record with the number of the running program counts as none", "ordinary-runner", T + "CLI/UpgradeBarrier.swift",
     "guard record.sequence > 0, record.sequence < running, case", "guard record.sequence > 0, record.sequence <= running, case"),
    ("M266 a record without a real number counts as none", "ordinary-runner", T + "CLI/UpgradeBarrier.swift",
     "guard record.sequence > 0, record.sequence < running, case", "guard record.sequence < running, case"),
    ("M267 a running assistant keeps its name because of an older update's record", "s4:live-rename", T + "CLI/LiveRename+Evidence.swift",
     "switch UpgradeBarrier.recordOfRunning() {",
     "switch UpgradeBarrier.readFile(UpgradeBarrier.Paths.live.installed, as: UpgradeBarrier.Installed.self) {"),
    ("M268 a running assistant is renamed although the record names another program", "s4:live-rename", T + "CLI/LiveRename+Evidence.swift",
     " && disk.executable.utf8.elementsEqual(UpgradeService.executableURL.path.utf8): break", ": break"),
]
if sys.platform.startswith("linux"):
    BREAKS.append(("M154 the menu's apt job leaves out python3.X-venv", "qs:18.", T + "CLI/QuickSetup/QuickSetupEnvironment.swift",
                   "        if let venv { packages.append(venv) }\n", "\n"))
if sys.platform == "darwin":
    BREAKS.append(("M175 a deletion that has begun is told as \"nothing was deleted\"", "s4:local-deletion", T + "CLI/AssistantLifecycle.swift",
                   "        guard Self.certain(result.code, standing) else { throw Refusal(.unavailable) }\n", "        _ = standing\n"))
    BREAKS.append(("M180 a change of the app whose outcome is open waits for the next request", "s4:local-deletion", T + "CLI/HostLocalCreation.swift",
                   "== .open { manager?.settleAssistantChanges() }\n", "== .open { _ = manager }\n"))
    BREAKS.append(("M179 a change that is done is told to the app as refused", "s4:local-deletion", T + "CLI/HostLocalCreation.swift",
                   "(submitted == nil ? reason : Failure.unavailable).rawValue", "reason.rawValue"))
    BREAKS.append(("M181 nobody can delete an assistant from the menu in the app before a phone was connected", "s4:local-deletion", T + "CLI/MainIdentity.swift",
                   "let keyless = doc.lifecycle == nil && ", "let keyless = doc.directory?.number == 1 && doc.lifecycle == nil && "))
    BREAKS.append(("M195 the notes about changes are read through a link in Briglia's data folder", "s4:local-deletion", T + "CLI/AssistantLifecycle+Journal.swift",
                   "            let machine = try UpgradeFiles.folder(Registry.Paths.live.machine, create: false)\n"
                   "            let dir = try UpgradeIntentStore.live.child(machine, \"assistant-operations\", create: false)\n",
                   "            let dir = try UpgradeFiles.folder(Registry.Paths.live.machine.appendingPathComponent(\"assistant-operations\"), create: false)\n"))
    BREAKS.append(("M182 a lost key is replaced by a new one", "s4:local-deletion", T + "CLI/MainIdentity.swift",
                   " && doc.directory?.digest.isEmpty == true\n", "\n"))
    BREAKS.append(("M189 the app's choice waits for ever once the first iPhone is connected", "s4:worker-picker", T + "CLI/HostLocalPicker.swift",
                   "in: doc, scope: .init(computer: op.computer, target: op.target)) else { return nil }", "in: doc, scope: evidence.scope) else { return nil }"))
    BREAKS.append(("M196 the app can't read an assistant's AI once the first one's settings are saved with iPhone access off", "s4:worker-picker",
                   T + "CLI/WorkerPickerPublic.swift", "try main.belongs(record), ", "record.stamp == (try main.identity.stamp()), "))
    BREAKS.append(("M190 the app's choice waits for ever when Briglia runs without the app", "s4:local-picker", T + "Services/Settings/SettingsWriter.swift",
                   "if HostLocalPicker.appGone { return Self.drop(stage, intent, .stale) }", "if false { return nil }"))
    BREAKS.append(("M199 New assistant in the app asks to turn Briglia on while an AI change waits", "s4:local-creation",
                   T + "Services/Settings/SettingsPendingStore.swift",
                   "guard doc.attempts.isEmpty, doc.slots.values.allSatisfy(\\.isEmpty) else { throw File.Unknown() }",
                   "guard doc.attempts.isEmpty else { throw File.Unknown() }"))
    BREAKS.append(("M242 no new assistant while the first one uses a saved server at a plain address", "s4:local-creation", T + "CLI/RoutePicker.swift",
                   "!server.keyed || !OpenRouterPinMap.trimmed(server.apiKey).isEmpty,\n",
                   "!server.keyed || ProviderServers.keySafe(server.baseURL),\n"))
    # The Mac app and an older update's record (2026-12-25).
    BREAKS.append(("M269 the app can't manage the others because of an older update's record", "s4:worker-picker", T + "CLI/ExtrasAPI+Operations.swift",
                   "installation(UpgradeBarrier.recordOfRunning(),",
                   "installation(UpgradeBarrier.readFile(UpgradeBarrier.Paths.live.installed, as: UpgradeBarrier.Installed.self),"))
    BREAKS.append(("M270 the app's check is out of date at once because of an older update's record", "s4:worker-picker", T + "CLI/ExtrasAPI+Operations.swift",
                   "switch UpgradeBarrier.recordOfRunning() {",
                   "switch UpgradeBarrier.readFile(UpgradeBarrier.Paths.live.installed, as: UpgradeBarrier.Installed.self) {"))
    BREAKS.append(("M271 the app can't start the others because of an older update's record", "s4:worker-picker", T + "CLI/ExtrasBoot.swift",
                   "switch UpgradeBarrier.recordOfRunning(paths) {",
                   "switch UpgradeBarrier.readFile(paths.installed, as: UpgradeBarrier.Installed.self) {"))
    BREAKS.append(("M272 the app can't change an AI because of an older update's record", "s4:worker-picker", T + "CLI/ExtrasWorker.swift",
                   "switch UpgradeBarrier.recordOfRunning(upgrade) {",
                   "switch UpgradeBarrier.readFile(upgrade.installed, as: UpgradeBarrier.Installed.self) {"))
    BREAKS.append(("M273 the app changes an AI although the record names another program", "s4:worker-picker", T + "CLI/ExtrasWorker.swift",
                   "disk.version == adaCLIVersion &&\n            disk.executable == UpgradeService.executableURL.path: break",
                   "disk.version == adaCLIVersion: break"))
    # The same as M274, from the deletion in Terminal to the next start.
    BREAKS.append(("M277 a deletion in Terminal keeps the others off after a restart of the Mac", "assistants-upgrade-restart",
                   T + "CLI/ExtrasOwnership.swift",
                   "($0.value.ticket.scope == launch.scope && $0.value.ticket.matches(doc))", "$0.value.ticket.scope == launch.scope"))
# Sections that run only when they are named: the full control run skips them.
NAMED_ONLY = ("ordinary-worker-locks", "assistants-upgrade-restart", "s4:local-creation", "s4:local-deletion", "s4:local-picker",
              "s4:worker-picker")


def run(cmd, cwd, timeout=None, env=None):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)


def build(tree, scratch):
    r = run(["swift", "build", "--build-system", "native", *LINUX_JOBS, "--scratch-path", str(scratch)], tree, timeout=3600)
    if r.returncode != 0:
        raise RuntimeError("build failed:\n" + (r.stdout + r.stderr)[-3000:])
    out = run(["swift", "build", "--build-system", "native", "--scratch-path", str(scratch), "--show-bin-path"], tree).stdout.strip()
    return Path(out) / "briglia"


def selftest(binary, workdir, section):
    link = Path(workdir) / "briglia-mbreak"
    if link.exists():
        link.unlink()
    try:
        os.link(binary, link)
    except OSError:
        shutil.copy2(binary, link)
    env = {k: v for k, v in os.environ.items() if not k.startswith("BRIGLIA_")}
    # The selftest makes its own scratch roots; never the live install.
    env["XDG_CONFIG_HOME"] = str(Path(workdir) / "outer-config")
    env["XDG_DATA_HOME"] = str(Path(workdir) / "outer-data")
    if section and section[:3] in ("rt:", "qs:"):
        cmd = "__private-runtime-selftest" if section.startswith("rt:") else "__quicksetup-selftest"
        args = [str(link), cmd, "--only", section[3:]]
    elif section and section.startswith("s4"):
        # Stage 4 (MULTI_ASSISTANT_PLAN §28): its own selftest, "s4" = all of it.
        sub = section[3:]
        args = [str(link), "__stage4-selftest"] + (["--only", sub] if sub else [])
    else:
        args = [str(link), "__multi-assistant-selftest"] + (["--only", section] if section else [])
    return run(args, workdir, timeout=1800, env=env)


def mutate(tree, rel, old, new):
    path = tree / rel
    text = path.read_text()
    if text.count(old) != 1:
        raise RuntimeError(f"break anchor moved: {rel}: {old!r} (found {text.count(old)})")
    path.write_text(text.replace(old, new))
    return text


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep-build")
    ap.add_argument("--only")
    ap.add_argument("--skip-control", action="store_true")
    ap.add_argument("--verbose", action="store_true", help="print the selftest output of a break that was not caught")
    args = ap.parse_args()
    work = Path(tempfile.mkdtemp(prefix="briglia-mbreak-"))
    tree = work / "tree"
    tree.mkdir()
    for name in ("Package.swift", "Package.resolved"):
        shutil.copy2(ROOT / name, tree / name)
    shutil.copytree(ROOT / "TelegramConcierge", tree / "TelegramConcierge")
    shutil.copytree(ROOT / "BrigliaLink", tree / "BrigliaLink")  # second target of Package.swift since phone stage S0
    shutil.copytree(ROOT / "scripts", tree / "scripts")
    scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = 0
    executed = 0
    try:
        binary = build(tree, scratch)
        if not args.skip_control:
            r = selftest(binary, work, None)
            ok = r.returncode == 0
            if ok and (not args.only or any(b[1].startswith("s4") and b[0].split()[0] in args.only.split(",") for b in BREAKS)):
                r = selftest(binary, work, "s4")
                ok = r.returncode == 0
            for extra in sorted({b[1] for b in BREAKS if (b[1][:3] in ("rt:", "qs:") or b[1] in NAMED_ONLY)
                                 and (not args.only or b[0].split()[0] in args.only.split(","))}):
                if ok:
                    r = selftest(binary, work, extra)
                    ok = r.returncode == 0
            print(("✔" if ok else "✖") + " positive control: unmodified copy passes every section", flush=True)
            if not ok:
                print((r.stdout + r.stderr)[-3000:])
                return 1
        for entry in BREAKS:
            label, section, rel = entry[0], entry[1], entry[2]
            old, new = (entry[3], entry[4]) if len(entry) == 5 else (None, None)
            if args.only and label.split()[0] not in args.only.split(","):
                continue
            edits = rel if isinstance(rel, list) else [(rel, old, new)]
            originals = {}
            for erel, eold, enew in edits:
                text = mutate(tree, erel, eold, enew)
                originals.setdefault(erel, text)
            try:
                binary = build(tree, scratch)
                r = selftest(binary, work, section)
                caught = r.returncode != 0
                failed = [l for l in r.stdout.splitlines() if l.startswith("✖")]
                print(("✔" if caught else "✖") + f" {label}: section {section} fails"
                      + (f" ({failed[0][2:90]}…)" if caught and failed else ""), flush=True)
                failures += 0 if caught else 1
                executed += 1
                if not caught and args.verbose:
                    print((r.stdout + r.stderr)[-6000:])
            finally:
                for erel, text in originals.items():
                    (tree / erel).write_text(text)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    print(f"\n{executed - failures}/{executed} deliberate breaks caught")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
