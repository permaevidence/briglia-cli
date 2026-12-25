#!/usr/bin/env python3
"""Deliberate breaks for the GPT editing profile, stage S2
(GPT_APPLY_PATCH_PLAN §14.11 and amendment A1).

Same method as codex_patch_break_test.py: copy the tree to a scratch
directory, build once (positive control: `__gpt-profile-selftest` passes),
then apply one mutation at a time, rebuild incrementally and require the
NAMED check (a label prefix) to be reported as failed (✖). The repository is
never modified.

Usage: python3 scripts/gpt_profile_break_test.py [--keep-build DIR] [--only S1,S2] [--verbose] [--dry-anchors]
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
S = "TelegramConcierge/Services/"
C = S + "CodexPatch/"
FIXTURES = ROOT / "scripts/fixtures/codex-apply-patch"
# Which selftest a break is judged by (default: the GPT profile selftest).
GP_RUN = ["__gpt-profile-selftest", "--fixtures", str(FIXTURES)]
SIWC_RUN = ["__siwc-selftest", "--only", "gpt-patch"]
SUB_RUN = ["__subscription-selftest"]

# (id label, failing check prefix, [(file, old, new), ...][, selftest args])
BREAKS = [
    ("P13 .standard list includes the GPT apply_patch", "U .standard list is byte-identical", [("TelegramConcierge/Models/ToolModels+GPT.swift",
        "        guard editing.isGPT else { return tools }", "        guard editing.isGPT else { return tools + [applyPatchGPT] }")]),
    ("P14 one byte of a .standard description changed", "U standard file-tool definitions match the frozen hash", [("TelegramConcierge/Models/ToolModels.swift",
        "description: \"Reads a file from the local filesystem. You can access any file directly by using this tool.",
        "description: \"Reads a file from the local filesystem. You can access any file directly by using this tool!")]),
    ("P15 unknown model resolved GPT", "R unknown model → standard", [(C + "GPTEditing.swift",
        "        guard switchOn, GPTModelMatcher.isGPT(model) else { return .standard }", "        guard switchOn else { return .standard }")]),
    ("A1a matcher accepts major 4", "M matcher refuses gpt-4.1", [(C + "GPTEditing.swift",
        "    static let minimumMajor = 5", "    static let minimumMajor = 4")]),
    ("A1b loose substring match", "M matcher refuses my-gpt-6-finetune", [(C + "GPTEditing.swift",
        "        guard name.hasPrefix(\"gpt-\") else { return false }\n        let rest = name.dropFirst(4)",
        "        guard let at = name.range(of: \"gpt-\") else { return false }\n        let rest = name[at.upperBound...]")]),
    ("A1c provider prefix not stripped", "M matcher accepts openai/gpt-5.6-luna", [(C + "GPTEditing.swift",
        "        guard let slash = trimmed.lastIndex(of: \"/\") else { return trimmed }", "        guard let slash = trimmed.lastIndex(of: \"/\"), false else { return trimmed }")]),
    ("A1d freeform on an unverified route", "R OpenCode Responses → JSON", [(C + "GPTEditing.swift",
        "    static let freeformHosts: Set<String> = [\"openrouter.ai\", \"api.openai.com\"]", "    static let freeformHosts: Set<String> = [\"openrouter.ai\", \"api.openai.com\", \"opencode.ai\"]")]),
    ("OAI1 OpenAI-key route not freeform (review L2)", "R OpenAI key (api.openai.com Responses) → freeform", [(C + "GPTEditing.swift",
        "    static let freeformHosts: Set<String> = [\"openrouter.ai\", \"api.openai.com\"]", "    static let freeformHosts: Set<String> = [\"openrouter.ai\"]")]),
    ("P17 SIWC route not freeform (stage 3)", "R Sign in with ChatGPT route → freeform", [(C + "GPTEditing.swift",
        "        if context.siwc != nil || context.siwcFailure != nil { return .freeformVerified }",
        "        if context.siwc != nil || context.siwcFailure != nil { return .jsonOnly }")]),
    ("N0 legacy ChatGPT endpoint not pinned", "R legacy ChatGPT credential on any other endpoint → JSON", [(C + "GPTEditing.swift",
        "            return context.endpoint == SubscriptionEndpoint.inference ? .freeformVerified : .jsonOnly",
        "            return .freeformVerified")]),
    ("N0b legacy ChatGPT route not freeform", "R legacy ChatGPT route at its pinned endpoint → freeform", [(C + "GPTEditing.swift",
        "            return context.endpoint == SubscriptionEndpoint.inference ? .freeformVerified : .jsonOnly",
        "            return .jsonOnly")]),
    ("P29 switch ignored", "R stored off read by the switch", [(C + "GPTEditing.swift",
        "    static var isOn: Bool { storedOn && !environmentForcesOff }", "    static var isOn: Bool { !environmentForcesOff }")]),
    ("P30 environment variable ignored", "R BRIGLIA_GPT_PATCH=0 forces off", [(C + "GPTEditing.swift",
        "    static var isOn: Bool { storedOn && !environmentForcesOff }", "    static var isOn: Bool { storedOn }")]),
    ("P31 form file kept after /deleteuserdata", "R deleteAll removes the file", [(C + "GPTEditing.swift",
        "            try FileManager.default.removeItem(at: Self.fileURL)\n", "")]),
    ("S1 form record not version-bound", "R a record from another Briglia version retries freeform once", [(C + "GPTEditing.swift",
        "        return load()[key] == adaCLIVersion", "        return load()[key] != nil")]),
    ("P32 grammar altered", "U grammar = vendored apply_patch.lark", [(C + "GPTFreeform.swift",
        "start: begin_patch hunk+ end_patch", "start: begin_patch hunk* end_patch")]),
    ("S2 whitelist grant missing", "U GPT child whitelist naming apply_patch grants it", [(S + "SubagentRunner.swift",
        "                allowed.formUnion(AvailableTools.gptPatchGrantingNames)\n", "")]),
    ("P43 cross-profile mid-run change applied partially", "L GPT run: a mid-run switch to a non-GPT model", [(C + "GPTEditing.swift",
        "            return ctx\n        }\n        return runContext\n", "            return ctx\n        }\n        var partial = fresh\n        partial.editing = current\n        return partial\n")]),
    ("S3 transition not monotonic", "L transition is monotonic", [(C + "GPTEditing.swift",
        "        guard !transitioned, current.form == .freeform else { return false }", "        guard current.form == .freeform || transitioned else { return false }")]),
    ("P40 engine chosen by argument shape", "D a standard-stamped apply_patch goes to the legacy executor", [(S + "ToolExecutor.swift",
        "            if editing.isGPT { return await executeGPTApplyPatch(call) }", "            if editing.isGPT || call.function.arguments.contains(\"\\\"input\\\"\") { return await executeGPTApplyPatch(call) }")]),
    ("S4 unstamped apply_patch not refused", "D an unstamped apply_patch fails closed", [(S + "ToolExecutor.swift",
        "            guard let editing = call.editing else {\n                return ToolResultMessage(toolCallId: call.id, content: Self.unstampedPatchRefusal)\n            }",
        "            let editing = call.editing ?? .gptJSON")]),
    ("P33 success inferred from text (verification)", "D failure with a \"success\":true-like filename emits no verification", [(S + "ProjectInstructions.swift",
        "        if let outcome {\n            // GPT_APPLY_PATCH_PLAN §9.1", "        if let outcome, false {\n            // GPT_APPLY_PATCH_PLAN §9.1")]),
    ("P34 verification not injected for a GPT success", "D success with an \"error\"-like filename still verifies", [(S + "ProjectInstructions.swift",
        "            guard outcome.status == .applied || (outcome.status == .partial && !outcome.changed.isEmpty) else { return nil }",
        "            guard false else { return nil }")]),
    ("P42 committed patch relabelled after cancellation", "D /stop during a commit", [(S + "ToolExecutor+GPTPatch.swift",
        "            return await worker.value\n", "            let value = await worker.value\n            if Task.isCancelled { return GPTPatchApplied(text: \"cancelled\", outcome: .refused(.cancelled), evidence: .init()) }\n            return value\n")]),
    ("P24b caller cancellation never reaches preflight", "D cancelled before the first mutation", [(S + "ToolExecutor+GPTPatch.swift",
        "        } onCancel: {\n            flag.set()\n            GPTPatchSerializer.shared.cancel(ticket)\n        }", "        } onCancel: {\n            _ = flag; _ = ticket\n        }")]),
    ("P23 Move destination not claim-checked", "D claims cover every path of a GPT patch", [(C + "CodexPatchEngine.swift",
        "            if let move = hunk.movePath { raw.append(move) }\n", "")]),
    ("P49 status/telemetry classified from text", "D stage/telemetry/status classification follows the typed outcome", [(S + "ToolExecutor+GPTPatch.swift",
        "        editOutcome.map { $0.status != .applied } ?? textCheck(content)", "        textCheck(content)")]),
    ("P22 heredoc with trailing command intercepted", "I does not intercept: trailing command (P22)", [(S + "ToolExecutor+GPTPatch.swift",
        "        guard after.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }\n", "")]),
    ("S5 unquoted heredoc with expansions intercepted", "I does not intercept: unquoted body with $", [(S + "ToolExecutor+GPTPatch.swift",
        "        if !quoted, containsScalar(bodyText,", "        if false, containsScalar(bodyText,")]),
    ("S6 standard bash intercepted", "I a standard-stamped bash call is never intercepted", [(S + "ToolExecutor+GPTPatch.swift",
        "        guard call.function.name == \"bash\", call.editing?.isGPT == true,", "        guard call.function.name == \"bash\",")]),
    ("S7 evidence published before delivery", "K no GPT record until the result is committed", [(S + "ToolExecutor+Filesystem.swift",
        "            message.gptEvidence = GPTEvidenceSettlement(receipts: [receipt])\n",
        "            message.gptEvidence = GPTEvidenceSettlement(receipts: [receipt])\n            await message.gptEvidence?.publish()\n")]),
    ("P50 zero-line read credited", "K zero-line read earns no receipt", [(S + "ToolExecutor+GPTPatch.swift",
        "              let returned = object[\"returned_lines\"] as? Int, returned >= 1 else { return nil }",
        "              let returned = object[\"returned_lines\"] as? Int, returned >= 0 else { return nil }")]),
    ("P51 GPT record from a post-read stat", "K an in-place write between open and read earns nothing", [(S + "ToolExecutor+GPTPatch.swift",
        "        guard let observed = observation.observed, observed.before.sameState(as: observed.after) else { return nil }",
        "        guard let observed = observation.observed else { return nil }"),
        (S + "ToolExecutor+GPTPatch.swift",
        "        return GPTEvidence.Receipt(key: observation.keyBefore, identity: observed.before, source: .gptReadFile)",
        "        return GPTEvidence.Receipt(key: observation.keyBefore, identity: current, source: .gptReadFile)"),
        (S + "ToolExecutor+GPTPatch.swift",
        "              current.sameState(as: observed.before) else { return nil }",
        "              true else { return nil }")]),
    ("R1 bytes not bound to the requested path (away and back)", "K alias retargeted away and back", [(S + "ToolExecutor+GPTPatch.swift",
        "              current.sameState(as: observed.before) else { return nil }", "              true else { return nil }")]),
    ("R1b receipt without a descriptor observation", "K an observation that never read earns nothing", [(S + "ToolExecutor+GPTPatch.swift",
        "        guard let observed = observation.observed, observed.before.sameState(as: observed.after) else { return nil }",
        "        guard let observed = observation.observed ?? ((try? FileIdentity.lstatPath(observation.keyBefore)) ?? nil).map({ GPTReadObservation.Observed(before: $0, after: $0) }), observed.before.sameState(as: observed.after) else { return nil }")]),
    ("R3 explicit context not checked", "L an explicit cross-profile context is replaced by the run's own", [(C + "GPTEditing.swift",
        "        guard candidate == current else { return runContext }\n", "")]),
    ("R4a registry not scoped", "L the same call id in another scope never collides", [(S + "ToolExecutor+GPTPatch.swift",
        "        lock.lock(); defer { lock.unlock() }; return running[scope]?.contains(callID) == true",
        "        lock.lock(); defer { lock.unlock() }; return running.values.contains { $0.contains(callID) }")]),
    ("R4b stale outcome kept on reuse", "L a reused call id: the new call is running and the old outcome is gone", [(S + "ToolExecutor+GPTPatch.swift",
        "        settled[scope]?.removeValue(forKey: callID)\n        touch(scope)\n        lock.unlock()\n    }\n\n    /// Pre-release review B1: a GPT patch call",
        "        touch(scope)\n        lock.unlock()\n    }\n\n    /// Pre-release review B1: a GPT patch call")]),
    ("R2b publication not admitted inside the tracker", "K cancelled during publication (single receipt)", [(S + "FileTimeTracker.swift",
        "        guard !Task.isCancelled else { return false }\n        publishGPT(receipt)", "        publishGPT(receipt)")]),
    ("R2c forget not admitted inside the tracker", "K cancelled during publication (forget + receipt)", [(S + "FileTimeTracker.swift",
        "        guard !Task.isCancelled else { return false }\n        forgetGPT(key: key)", "        forgetGPT(key: key)")]),
    ("R4c owed scope evicted", "L an unconsumed (pinned) scope survives", [(S + "ToolExecutor+GPTPatch.swift",
        "              let index = scopeOrder.firstIndex(where: { running[$0] == nil && (pins[$0] ?? 0) == 0 }) {",
        "              let index = scopeOrder.firstIndex(where: { running[$0] == nil }) {")]),
    ("R4d last release does not retire", "L the last release retires the scope", [(S + "ToolExecutor+GPTPatch.swift",
        "        if left == 0, running[scope] == nil {\n            settled.removeValue(forKey: scope)", "        if left == 0, running[scope] == nil, false {\n            settled.removeValue(forKey: scope)")]),
    ("R5 description error classified", "X does not classify the entry's description", [(C + "GPTFreeform.swift",
        "        param == base + \".type\" || param == base + \".format\" || param.hasPrefix(base + \".format.\")",
        "        param.hasPrefix(base + \".\") || param == base + \".format\" || param.hasPrefix(base + \".format.\")")]),
    ("S8 stale receipt published", "K a receipt for a version that changed before delivery is not published", [(S + "ToolExecutor+GPTPatch.swift",
        "            guard let now = try? FileIdentity.lstatPath(receipt.key), now.sameState(as: receipt.identity) else { continue }\n            guard await FileTimeTracker.shared.publishGPTIfAdmitted(receipt) else { return }",
        "            guard await FileTimeTracker.shared.publishGPTIfAdmitted(receipt) else { return }")]),
    ("P20 GPT record unlocks edit_file", "K a GPT patch record never unlocks edit_file", [(S + "FileTimeTracker.swift",
        "        gptSnapshots[receipt.key] = GPTEvidence.Record(identity: receipt.identity, recordedAt: Date(), source: receipt.source)",
        "        gptSnapshots[receipt.key] = GPTEvidence.Record(identity: receipt.identity, recordedAt: Date(), source: receipt.source)\n        if let (m, s) = Self.currentStat(path: receipt.key) { snapshots[receipt.key] = Snapshot(mtime: m, size: s, readAt: Date()) }")]),
    ("P21 shell read recorded on exit != 0", "H not credited: exit ≠ 0", [(S + "ToolExecutor+GPTPatch.swift",
        "              object[\"exit_code\"] as? Int == 0, object[\"status\"] as? String == \"exited\" else { return nil }",
        "              object[\"status\"] as? String == \"exited\" else { return nil }")]),
    ("P47 multi-operand shell read credited", "H not recognised: cat D/a.txt D/b.txt", [(S + "ToolExecutor+GPTPatch.swift",
        "        return operands.count == 1 ? operands[0] : nil", "        return operands.first")]),
    ("P48 empty-output read credited", "H not credited: empty output from a non-empty file", [(S + "ToolExecutor+GPTPatch.swift",
        "        guard !stdout.isEmpty || (before.size == 0 && isPlainCat(command)) else { return nil }\n", "")]),
    ("P16 custom call accepted for an unexposed tool", "W decoder refuses a custom call when freeform is not exposed", [(S + "ResponsesModels.swift",
        "allowedTools.contains(name), freeformTools.contains(name),", "allowedTools.contains(name),")]),
    ("P18 semantic replay emits custom when not exposed", "W JSON-form request: a native custom round replays semantically", [(S + "OpenRouterService+Responses.swift",
        "                    if freeformPatch, let patch = GPTFreeform.patchInput(call) {", "                    if let patch = GPTFreeform.patchInput(call) {")]),
    ("P37 function output for a custom item", "W its output is a string custom_tool_call_output", [(S + "OpenRouterService+Responses.swift",
        "                if customCallIDs.contains(mapped[result.toolCallId]!) {", "                if false, customCallIDs.contains(mapped[result.toolCallId]!) {")]),
    ("S9 freeform not emitted", "W freeform request: Codex grammar tool in apply_patch's slot", [(S + "ResponsesAdapter.swift",
        "                if context.editing.form == .freeform, tool.function.name == \"apply_patch\" { return GPTFreeform.customToolEntry() }\n", "")]),
    ("S10 repair widens the allowlist", "W repair never widens the executable allowlist", [(S + "ResponsesAdapter.swift",
        "        return foreign.subtracting(exposed)", "        return foreign")]),
    ("S11 stamp not copied", "W the call carries the producing request's stamp", [(S + "ToolArgumentHint.swift",
        "            copy.editing = editing\n", "")]),
    ("P41 classifier accepts a generic tools 400", "X does not classify a generic `tools` error", [(C + "GPTFreeform.swift",
        "                if namesTypeOrFormat(param, entry.param) || (param == entry.param && typeCodes.contains(code)) {", "                if param.hasPrefix(\"tools\") {")]),
    ("S12 unknown code classified", "X does not classify an unknown code", [(C + "GPTFreeform.swift",
        "            guard let param = error[\"param\"] as? String, let code = error[\"code\"] as? String, refusalCodes.contains(code) else { continue }",
        "            guard let param = error[\"param\"] as? String, let code = error[\"code\"] as? String else { continue }")]),
    ("L1 live custom-type refusal not recognised", "X live fixture or-gpt41mini-openai.json: classified = true", [(C + "GPTFreeform.swift",
        "            if let code = error[\"code\"] as? String, refusalCodes.contains(code), message.contains(\"'custom'\") {",
        "            if let code = error[\"code\"] as? String, refusalCodes.contains(code), message.contains(\"'custom'\"), false {")]),
    ("L2 live grammar refusal not recognised", "X live fixture or-badgrammar-openai.json: classified = true", [(C + "GPTFreeform.swift",
        "            if message.hasPrefix(larkRefusalPrefix) {", "            if message.hasPrefix(larkRefusalPrefix), false {")]),
    ("L3 OpenRouter validation refusal not recognised", "X live fixture or-badsyntax.json: classified = true", [(C + "GPTFreeform.swift",
        "            guard let entry = entries.first(where: { $0.path == path }) else { continue }",
        "            guard let entry = entries.first(where: { $0.path == path }), false else { continue }")]),
    ("L4 any `tools` refusal classified", "X live `tools` refusal naming another type is not classified", [(C + "GPTFreeform.swift",
        "refusalCodes.contains(code), message.contains(\"'custom'\") {", "refusalCodes.contains(code) {")]),
    ("L5 validation index not checked", "X live validation refusal at another tool's index is not classified", [(C + "GPTFreeform.swift",
        "            guard let entry = entries.first(where: { $0.path == path }) else { continue }",
        "            guard let entry = entries.first(where: { $0.path.count == path.count }) else { continue }")]),
    ("L6 refusal code not required on the `tools` rule", "X live `tools` refusal with a non-refusal code is not classified", [(C + "GPTFreeform.swift",
        "            if let code = error[\"code\"] as? String, refusalCodes.contains(code), message.contains(\"'custom'\") {",
        "            if let code = error[\"code\"] as? String, message.contains(\"'custom'\") {")]),
    ("P19 transition without notice", "X exactly one notice", [(S + "OpenRouterService.swift",
        "                if first { await editingRun.notify(GPTPatchRoute.transitionNotice) }\n", "")]),
    ("P36 prompt not rebuilt after a transition", "X the resend's prompt is rebuilt for JSON", [(S + "OpenRouterService.swift",
        "                persona: persona, editing: context.editing, lane: lane\n            )\n            rebuilt.imageLog = imageLog",
        "                persona: persona, editing: .gptFreeform, lane: lane\n            )\n            rebuilt.imageLog = imageLog")]),
    ("S13 rejection not recorded", "X the route is recorded; the next run starts in JSON", [(S + "OpenRouterService.swift",
        "            let first = GPTPatchFormStore.shared.recordRejection(GPTPatchRoute.key(context))", "            let first = true")]),
    ("S14 prompt bullet not switched", "P GPT system prompt: no `edit_file` anywhere", [(S + "OpenRouterService+Preparation.swift",
        "        guard editing.isGPT else { return standardEditingBullet() }", "        guard editing.isGPT, false else { return standardEditingBullet() }")]),
    # Stage 3 (ChatGPT routes, namespaced classifier, streamed refusals).
    ("N1 namespaced custom entries ignored", "Y classifies a namespaced entry's format", [(C + "GPTFreeform.swift",
        "            } else if tool[\"type\"] as? String == \"namespace\", let inner = tool[\"tools\"] as? [[String: Any]] {",
        "            } else if false, let inner = tool[\"tools\"] as? [[String: Any]] {")]),
    ("N2 the namespace itself counted as the entry", "Y does not classify the namespace itself", [(C + "GPTFreeform.swift",
        "                for (j, entry) in inner.enumerated() where entry[\"type\"] as? String == \"custom\" {",
        "                out.append(CustomEntry(param: \"tools[\\(i)]\", path: [.key(\"tools\"), .index(i)]))\n                for (j, entry) in inner.enumerated() where entry[\"type\"] as? String == \"custom\" {")]),
    ("C1 SIWC capability refusal not routed to the fallback", "Y SIWC transport: unsupported_capability at the custom entry", [(S + "ResponsesStream.swift",
        "                    if let custom = GPTCustomToolRejection.classifySIWCCapability(",
        "                    if false, let custom = GPTCustomToolRejection.classifySIWCCapability(")]),
    ("C2 SIWC capability rule ignores the param", "Y SIWC unsupported_capability elsewhere does not classify", [(C + "GPTFreeform.swift",
        "        guard entries.contains(where: { param == $0.param || namesTypeOrFormat(param, $0.param) }) else { return nil }\n", "")]),
    ("T1 streamed grammar refusal not recognised", "Y live SSE fixture or-badgrammar.json: stream-classified = true", [(C + "GPTFreeform.swift",
        "              message.hasPrefix(larkRefusalPrefix) else { return nil }",
        "              message.hasPrefix(larkRefusalPrefix), false else { return nil }")]),
    ("T7 assembler does not record streamed output", "Y a lark failure after a streamed output item is not a refusal", [
        (S + "ResponsesStream.swift", "        if type.hasSuffix(\".delta\") || type.hasPrefix(\"response.output_\") || type.hasPrefix(\"response.content_part\")",
         "        if type.hasSuffix(\".delta\") || type.hasPrefix(\"response.content_part\")"),
        (S + "ResponsesStream.swift", "        case \"response.output_item.added\", \"response.output_item.done\":\n            sawOutput = true\n",
         "        case \"response.output_item.added\", \"response.output_item.done\":\n")]),
    ("T2 any streamed failure classified", "Y live SSE fixture or-badgrammar-bedrock.json: stream-classified = false", [(C + "GPTFreeform.swift",
        "              let error = object[\"error\"] as? [String: Any], let message = error[\"message\"] as? String,\n              message.hasPrefix(larkRefusalPrefix) else { return nil }",
        "              object[\"error\"] is [String: Any] else { return nil }")]),
    ("F1 ambiguous empty incomplete classified again (Codex S3 R1)", "Y ChatGPT empty incomplete (no reason) is not a refusal", [(C + "GPTFreeform.swift",
        "              object[\"status\"] as? String == \"failed\",", "              object[\"status\"] != nil,"),
        (C + "GPTFreeform.swift",
        "              let error = object[\"error\"] as? [String: Any], let message = error[\"message\"] as? String,\n              message.hasPrefix(larkRefusalPrefix) else { return nil }",
        "              true else { return nil }")]),
    ("F1b SIWC empty incomplete transitions (Codex S3 R1)", "gpt-patch: SIWC empty incomplete (no reason) surfaces", [(C + "GPTFreeform.swift",
        "              object[\"status\"] as? String == \"failed\",", "              object[\"status\"] != nil,"),
        (C + "GPTFreeform.swift",
        "              let error = object[\"error\"] as? [String: Any], let message = error[\"message\"] as? String,\n              message.hasPrefix(larkRefusalPrefix) else { return nil }",
        "              true else { return nil }")], SIWC_RUN),
    ("T6 streamed output ignored", "Y a lark failure after a streamed output item is not a refusal", [(C + "GPTFreeform.swift",
        "        guard !streamedOutput, bytes.count <= ResponsesLimits.recordBytes, !customEntries(requestBody).isEmpty,",
        "        guard bytes.count <= ResponsesLimits.recordBytes, !customEntries(requestBody).isEmpty,")]),
    ("T8 terminal output ignored", "Y a lark failure with terminal output is not a refusal", [(C + "GPTFreeform.swift",
        "              let output = object[\"output\"] as? [Any], output.isEmpty,", "              object[\"output\"] is [Any],")]),
    ("T12 output array not required", "Y a lark failure without an explicit output array is not a refusal", [(C + "GPTFreeform.swift",
        "              let output = object[\"output\"] as? [Any], output.isEmpty,", "              (object[\"output\"] as? [Any])?.isEmpty != false,")]),
    ("T9 decode does not classify streamed refusals", "Y decodeRound: a streamed grammar refusal becomes", [(S + "ResponsesAdapter.swift",
        "            if let refusal = GPTCustomToolRejection.classifyTerminal(",
        "            if false, let refusal = GPTCustomToolRejection.classifyTerminal(")]),
    ("T11 terminal capped at an error body's size", "Y a lark refusal whose terminal echoes a large tool list", [(C + "GPTFreeform.swift",
        "        guard !streamedOutput, bytes.count <= ResponsesLimits.recordBytes, !customEntries(requestBody).isEmpty,",
        "        guard !streamedOutput, bytes.count <= 64 * 1024, !customEntries(requestBody).isEmpty,")]),
    ("S3e SIWC loses the foreign-call repair", "gpt-patch: SIWC repair: a GPT model's namespaced edit_file", [(S + "ResponsesAdapter.swift",
        "                                                    blockedForeignNames: blockedForeignNames(context.editing, exposed: allowed),",
        "                                                    blockedForeignNames: requiredNamespace == nil ? blockedForeignNames(context.editing, exposed: allowed) : [],")], SIWC_RUN),
    ("W3 legacy request keeps apply_patch a function", "Y legacy ChatGPT request: Codex grammar tool", [(S + "ResponsesAdapter.swift",
        "                if context.editing.form == .freeform, tool.function.name == \"apply_patch\" { return GPTFreeform.customToolEntry() }",
        "                if context.editing.form == .freeform, tool.function.name == \"apply_patch\", context.subscriptionGeneration == nil { return GPTFreeform.customToolEntry() }")]),
    # Pre-release review fixes (2026-11-09).
    ("B1a round order dropped", "Z.2 a round's patches run in the model's order", [(S + "ToolExecutor+GPTPatch.swift",
        "        return n > 0 && !bypassForTesting ? GPTPatchRoundOrder(count: n) : nil", "        return nil")]),
    ("B1b process-wide patch lock dropped", "Z.3 a main agent and a subagent patching one file never interleave", [(S + "ToolExecutor+GPTPatch.swift",
        "        if Self.bypassForTesting {\n            lock.lock(); defer { lock.unlock() }", "        if true {\n            lock.lock(); defer { lock.unlock() }")]),
    ("B1d a queued patch is not recorded as not started", "Z.5b …and the queued one is recorded as not started", [(S + "ToolExecutor.swift",
        "                            patchOrder.finish(patchTurn)\n                            GPTPatchSettlement.shared.recordNotStartedIfAbsent(scope: settlementScope, callID: call.id)\n",
        "                            patchOrder.finish(patchTurn)\n")]),
    ("B1e 'not started' overwrites a real result", "Z.5d 'not started' never replaces a settled or running patch", [(S + "ToolExecutor+GPTPatch.swift",
        "        guard running[scope]?.contains(callID) != true, settled[scope]?[callID] == nil else { lock.unlock(); return }\n", "")]),
    ("B1f a stopped waiter stays queued behind the lock", "Z.7d a patch stopped while it waits for another run's patch returns at once", [(S + "ToolExecutor+GPTPatch.swift",
        "        } onCancel: {\n            flag.set()\n            GPTPatchSerializer.shared.cancel(ticket)\n        }", "        } onCancel: {\n            flag.set(); _ = ticket\n        }")]),
    ("B1g the next turn never starts after an early finish", "Z.8 turns: 0 runs, 1 leaves early, 2 starts only after 0 finished", [(S + "ToolExecutor+GPTPatch.swift",
        "        while done.contains(next) { next += 1 }", "        if done.contains(next) { next += 1 }")]),
    # Codex round 1 (pre-release fixes), finding 2: a lock waiter is "not started".
    ("B1h a stopped lock waiter not recorded as not started", "Z.7e …and it is recorded as not started", [(S + "ToolExecutor+GPTPatch.swift",
        "outcome: .refused(.cancelled), notStarted: true)\n                    GPTPatchSettlement.shared.finish(scope: scope, callID: callID, notStarted)",
        "outcome: .refused(.cancelled), notStarted: false)\n                    GPTPatchSettlement.shared.finish(scope: scope, callID: callID, notStarted)")]),
    ("B1i a stopped lock waiter returned without its not-executed binding", "Z.7e …and it is recorded as not started", [(S + "ToolExecutor+GPTPatch.swift",
        "        if applied.notStarted { result.outcomeBinding = OutcomeBinding(kind: .notExecuted) }\n", "")]),
    ("S1a a redacted shell read credited", "Z.10a a redacted cat of the file earns no receipt", [(S + "ToolExecutor+GPTPatch.swift",
        "        guard EditProtections.placeholder(in: stdout, placeholders) == nil else { return nil }\n", "")]),
    ("S1b a patch may write a current placeholder", "Z.10b a whole-file rewrite carrying the placeholder is refused", [(C + "CodexPatchEngine.swift",
        "            guard let p = EditProtections.placeholder(in: text, placeholders) else { continue }",
        "            guard let p = EditProtections.placeholder(in: text, placeholders), false else { continue }")]),
    ("S1c the bare [REDACTED: prefix refused", "Z.10d a line that only looks like a placeholder is allowed", [(C + "EditProtections.swift",
        "        return placeholders.first { text.contains($0) }", "        return placeholders.first { text.contains($0) } ?? \"[REDACTED:\"")]),
    # Codex round 1 (pre-release fixes), finding 1: service_key_env aliases.
    ("S1d bash no longer records its service_key_env aliases", "Z.10g a service_key_env alias is a current placeholder", [(S + "BashTools.swift",
        "        RedactionAliases.shared.record(resolution.resolved.keys)\n", "")]),
    ("S1e the placeholder set ignores recorded aliases", "Z.10g a service_key_env alias is a current placeholder", [(C + "EditProtections.swift",
        "            .union(BashTools.RedactionAliases.shared.labels)\n", "")]),
    ("S2a grep description names edit_file again", "Z.11 GPT tool list names no tool GPT lacks (gpt/json, web true, deferred true)", [("TelegramConcierge/Models/ToolModels+GPT.swift",
        "        (\"grep\", \"never build edit_file old_string or write_file content from a redacted grep line;\",\n                 \"never copy a redacted grep line into a patch;\"),\n", "")]),
    ("S2c read-only GPT child told to patch", "Z.11d a GPT child without apply_patch is not told to edit with it", [("TelegramConcierge/Models/ToolModels+GPT.swift",
        "                out.append(gptVariant(tool, canPatch: canPatch))", "                out.append(gptVariant(tool))")]),
    ("H1 workdir not reset per run", "Z.12f a new run forgets the previous run's directory", [(S + "ToolExecutor.swift",
        "    func setGPTSettlementScope(_ scope: String) { gptSettlementScope = scope; gptLastWorkdir = nil }",
        "    func setGPTSettlementScope(_ scope: String) { gptSettlementScope = scope }")]),
    ("H2 a later cd ignored by the hint", "Z.12c after `cd <abs> && …` the hint names that directory", [(S + "ToolExecutor+GPTPatch.swift",
        "        if trimmed.hasPrefix(\"cd \") {", "        if false, trimmed.hasPrefix(\"cd \") {")]),
    ("H3 any directory change ignored", "Z.12 working directory after `make; cd x` (workdir /a) is unknown", [(S + "ToolExecutor+GPTPatch.swift",
        "        if mayChangeDirectory(command) { return nil }\n", "")]),
    # SIWC wire (run in __siwc-selftest --only gpt-patch).
    ("S3a SIWC request without the grammar tool", "gpt-patch: request: every tool inside", [(S + "SIWC/ResponsesAdapter+SIWC.swift",
        "                if context.editing.form == .freeform, tool.function.name == \"apply_patch\" { return GPTFreeform.customToolEntry() }\n", "")], SIWC_RUN),
    ("S3b SIWC namespace refuses the custom tool", "gpt-patch: request: every tool inside", [(S + "SIWC/SIWCBody.swift",
        "            guard type == \"function\" || type == \"custom\" else {", "            guard type == \"function\" else {")], SIWC_RUN),
    ("S3c replayed custom call not namespaced", "gpt-patch: native replay", [(S + "SIWC/SIWCBody.swift",
        "    static let namespacedItemTypes: Set<String> = [\"function_call\", \"custom_tool_call\"]",
        "    static let namespacedItemTypes: Set<String> = [\"function_call\"]")], SIWC_RUN),
    ("S3d decoder ignores the namespace on custom calls", "gpt-patch: decoder refuses a custom call with a missing namespace", [(S + "ResponsesModels.swift",
        "                guard requiredNamespace == nil || item[\"namespace\"]?.responsesString == requiredNamespace,",
        "                guard true,")], SIWC_RUN),
    ("S2d SIWC body names edit_file again", "gpt-patch: the request body names no tool GPT lacks", [("TelegramConcierge/Models/ToolModels+GPT.swift",
        "        (\"grep\", \"never build edit_file old_string or write_file content from a redacted grep line;\",\n                 \"never copy a redacted grep line into a patch;\"),\n", "")], SIWC_RUN),
    # Legacy browser sign-in listener (run in __subscription-selftest).
    ("B1 legacy browser listener back on the standard policy", "real loopback listener accepts OpenAI's real-shaped callback", [(S + "SubscriptionBrowserLogin.swift",
        "    static let callbackPolicy = QuickSetupHTTPServer.Policy.legacyOAuthCallback",
        "    static let callbackPolicy = QuickSetupHTTPServer.Policy.standard")], SUB_RUN),
    ("B2 legacy refusal page promises a paste-back", "legacy listener: a refusal is a readable page", [(S + "SubscriptionBrowserLogin.swift",
        "    static let callbackPolicy = QuickSetupHTTPServer.Policy.legacyOAuthCallback",
        "    static let callbackPolicy = QuickSetupHTTPServer.Policy.oauthCallback")], SUB_RUN),
    # Retry a hard link once, then refuse it so the poll can report the extra open.
    ("X81-R4a the reader reopens a multiply linked auth.json",
     "neither reader nor poll retries a multiply linked credential", [
        (S + "SubscriptionAuth.swift", "        for _ in 0..<3 {", "        for attempt in 0..<3 {"),
        (S + "SubscriptionAuth.swift", "            if info.st_nlink == 0 { continue }",
         "            if info.st_nlink == 0 || (info.st_nlink > 1 && attempt == 0) { continue }")], SUB_RUN),
    # The fixture replaces only the first three descriptors. An unbounded loop
    # succeeds on open four and reaches the explicit failure assertion.
    ("X81-R4b the reader retries atomic replacements without a bound",
     "atomic replacement read is bounded", [(S + "SubscriptionAuth.swift",
        "        for _ in 0..<3 {", "        for _ in (0...) {")], SUB_RUN),
    # 0.2.71 Linux audit: the shell checks work on Unicode scalars ("\r\n" is
    # ONE Character, and Foundation's String search differs by platform).
    ("X2 heredoc body expansion check back on Characters", "I does not intercept: unquoted body with $ + combining mark", [(S + "ToolExecutor+GPTPatch.swift",
        "        if !quoted, containsScalar(bodyText, \"$`\\\\\") { return nil }",
        "        if !quoted, bodyText.contains(\"$\") || bodyText.contains(\"`\") || bodyText.contains(\"\\\\\") { return nil }")]),
    ("X3 double-quoted cd path check back on Characters", "I does not intercept: cd \"…$+combining mark…\" &&", [(S + "ToolExecutor+GPTPatch.swift",
        "            if first == \"\\\"\" && containsScalar(path, \"$`\\\\\") { return nil }",
        "            if first == \"\\\"\" && (path.contains(\"$\") || path.contains(\"`\") || path.contains(\"\\\\\")) { return nil }")]),
    ("X4 unquoted cd path check back on Characters", "I does not intercept: cd unquoted path with $ + combining mark", [(S + "ToolExecutor+GPTPatch.swift",
        "        guard !containsScalar(word, \"'\\\"\\\\$`;&|<>(){}*?[]~!#\") else { return nil }",
        "        guard !word.contains(where: { \"'\\\"\\\\$`;&|<>(){}*?[]~!#\".contains($0) }) else { return nil }")]),
    ("X5 heredoc CR not stripped before the delimiter compare", "I does not intercept: CRLF: early delimiter then statements", [(S + "ToolExecutor+GPTPatch.swift",
        "            if line.unicodeScalars.last == \"\\r\" { line.unicodeScalars.removeLast() }\n", "")]),
]
# Codex 0.2.71 Linux review P2: quote boundaries, word ends and option dashes on scalars.
BREAKS += [
    ("X7 quoted cd path closing quote found by Character search", "I does not intercept: cd '…' + combining mark, then statements", [(S + "ToolExecutor+GPTPatch.swift",
        "            guard let end = u[open...].firstIndex(of: first) else { return nil }\n            let path = String(String.UnicodeScalarView(u[open..<end]))",
        "            guard let end = s.dropFirst().firstIndex(of: Character(first)) else { return nil }\n            let path = String(String.UnicodeScalarView(u[open..<end]))")]),
    ("X8 unquoted cd path ends at a Character space", "I does not intercept: cd unquoted path, space + combining mark", [(S + "ToolExecutor+GPTPatch.swift",
        "        let end = u.firstIndex(of: \" \") ?? u.endIndex\n        let word = String(String.UnicodeScalarView(u[..<end]))",
        "        let end = s.firstIndex(of: \" \") ?? s.endIndex\n        let word = String(String.UnicodeScalarView(u[..<end]))")]),
    ("X9 cat option dash checked as a Character", "H not recognised: cat -\u0301opt.txt", [(S + "ToolExecutor+GPTPatch.swift",
        "                if !endOfOptions && a == \"-n\" { continue }\n                if !endOfOptions && a.unicodeScalars.first == \"-\" { return nil }",
        "                if !endOfOptions && a == \"-n\" { continue }\n                if !endOfOptions && a.hasPrefix(\"-\") { return nil }")]),
]
# Caught only on macOS: there `String.contains("\\n")` is Character-based and
# misses the "\\n" inside a "\\r\\n" Character (Linux Foundation finds it).
if sys.platform == "darwin":
    BREAKS.append(("X1 shell-read multi-line guard back on Characters", "H not recognised: cat D/cr␍⏎lf.txt", [(S + "ToolExecutor+GPTPatch.swift",
        "        guard !cmd.isEmpty, !cmd.unicodeScalars.contains(where: { $0 == \"\\n\" || $0 == \"\\r\" }) else { return nil }",
        "        guard !cmd.isEmpty, !cmd.contains(\"\\n\"), !cmd.contains(\"\\r\") else { return nil }")]))
# Caught only where Foundation's components(separatedBy:) does not split a
# "\r\n" Character (Linux); on macOS the old split happens to work.
if sys.platform.startswith("linux"):
    BREAKS.append(("X6 heredoc lines split by Foundation again", "I intercepts CRLF lines", [(S + "ToolExecutor+GPTPatch.swift",
        "        let lines = scalarLines(String(s))", "        let lines = String(s).components(separatedBy: \"\\n\")")]))


def run(cmd, cwd, timeout=None, env=None):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)


def build(tree, scratch):
    r = run(["swift", "build", "--build-system", "native", *LINUX_JOBS, "--scratch-path", str(scratch)], tree, timeout=3600)
    if r.returncode != 0:
        raise RuntimeError("build failed:\n" + (r.stdout + r.stderr)[-3000:])
    out = run(["swift", "build", "--build-system", "native", "--scratch-path", str(scratch), "--show-bin-path"], tree).stdout.strip()
    return Path(out) / "briglia"


def selftest(binary, workdir, args=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("BRIGLIA_")}
    env["XDG_CONFIG_HOME"] = str(Path(workdir) / "outer-config")
    env["XDG_DATA_HOME"] = str(Path(workdir) / "outer-data")
    return run([str(binary), *(args or GP_RUN)], workdir, timeout=900, env=env)


def check_anchors():
    bad = 0
    for label, _, edits, *_ in BREAKS:
        for rel, old, _ in edits:
            n = (ROOT / rel).read_text().count(old)
            if n != 1:
                bad += 1
                print(f"✖ anchor {label}: {rel}: found {n}: {old[:70]!r}")
    print(f"{len(BREAKS)} breaks, {bad} bad anchor(s)")
    return 1 if bad else 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep-build")
    ap.add_argument("--only")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--dry-anchors", action="store_true")
    args = ap.parse_args()
    if args.dry_anchors:
        return check_anchors()
    work = Path(tempfile.mkdtemp(prefix="briglia-gpbreak-"))
    tree = work / "tree"
    tree.mkdir()
    for name in ("Package.swift", "Package.resolved"):
        shutil.copy2(ROOT / name, tree / name)
    shutil.copytree(ROOT / "TelegramConcierge", tree / "TelegramConcierge")
    shutil.copytree(ROOT / "BrigliaLink", tree / "BrigliaLink")  # second target of Package.swift since phone stage S0
    scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = executed = 0
    try:
        binary = build(tree, scratch)
        for control in (GP_RUN, SIWC_RUN, SUB_RUN):
            r = selftest(binary, work, control)
            ok = r.returncode == 0
            print(("✔" if ok else "✖") + f" positive control: the unmodified copy passes {control[0]}", flush=True)
            if not ok:
                print((r.stdout + r.stderr)[-3000:])
                return 1
        for label, prefix, edits, *rest in BREAKS:
            if args.only and label.split()[0] not in args.only.split(","):
                continue
            originals = {}
            try:
                for rel, old, new in edits:
                    path = tree / rel
                    text = originals.get(rel) or path.read_text()
                    current = path.read_text()
                    if current.count(old) != 1:
                        raise RuntimeError(f"break anchor moved: {label}: {rel}: {old[:80]!r} (found {current.count(old)})")
                    originals.setdefault(rel, text)
                    path.write_text(current.replace(old, new))
                binary = build(tree, scratch)
                r = selftest(binary, work, rest[0] if rest else None)
                failed = [l for l in r.stdout.splitlines() if l.startswith("✖")]
                caught = r.returncode != 0 and any(l.startswith(f"✖ {prefix}") for l in failed)
                print(("✔" if caught else "✖") + f" {label}: '{prefix}' fails"
                      + (f" ({len(failed)} failing check(s))" if failed else ""), flush=True)
                failures += 0 if caught else 1
                executed += 1
                if not caught and args.verbose:
                    print((r.stdout + r.stderr)[-6000:])
            finally:
                for rel, text in originals.items():
                    (tree / rel).write_text(text)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    print(f"\n{executed - failures}/{executed} deliberate breaks caught")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
