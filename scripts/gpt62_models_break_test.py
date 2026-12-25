#!/usr/bin/env python3
"""Deliberate breaks for the GPT-6.2 tables and the 0.2.83 OpenRouter picker.

Same method as gpt_profile_break_test.py: copy the tree to a scratch
directory, build once (positive controls: every selftest a break is judged
by passes on the unmodified copy), then apply one mutation at a time,
rebuild incrementally and require the NAMED check (a label prefix) to be
reported as failed (✖). The repository is never modified.

Every binary this script runs is a hard link under a private process name
beside the built one (never `briglia`): on macOS the preferences domain
follows the executable name.

Usage: python3 scripts/gpt62_models_break_test.py [--keep-build DIR] [--only B1,B2] [--verbose] [--dry-anchors]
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
CLI = "TelegramConcierge/CLI/"
Q = "TelegramConcierge/Resources/QuickSetup/"
FIXTURES = ROOT / "scripts/fixtures/codex-apply-patch"
LINK_NAME = "briglia-gpt62-break"

PROVIDER = ["__provider-selftest"]
TELEGRAM = ["__telegram-menu-selftest"]
PIN = ["__or-pin-selftest"]
GP = ["__gpt-profile-selftest", "--fixtures", str(FIXTURES), "--only", "M,R,G"]
SIWC = ["__siwc-selftest", "--only", "gpt-patch"]
MENU = ["__menu-selftest"]
QUICKSETUP = ["__quicksetup-selftest"]
CONTROLS = [PROVIDER, TELEGRAM, PIN, GP, SIWC, MENU, QUICKSETUP]

EFFORT_ROW = '        if ["gpt-6-astra", "gpt-6.1-sol", "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.3-astra"].contains(where: {\n            model == $0 || model.hasPrefix($0 + "-20")\n        }) {\n            return ["low", "medium", "high", "xhigh", "max"]'

PRESETS = S + "OpenRouterPresets.swift"
PIN_RULES = S + "OpenRouterProviderPin.swift"
CREDENTIALS = "TelegramConcierge/Utilities/CredentialCatalog.swift"
WORKFLOW = CLI + "Menu/MenuWorkflow.swift"
RECOVERY = CLI + "Menu/OpenRouterKeyRecovery.swift"
SETTINGS = CLI + "QuickSetup/BrowserSettingsWorkflow.swift"

UNWRAP = r'''        var value = input[...]
        while let first = value.first, !value.dropFirst().isEmpty {
            if (first == "<" && value.last == ">") || ("'\"`".contains(first) && value.last == first) {
                value = value.dropFirst().dropLast()
            } else if let assignment = value.range(of: #"^(?:export\s+)?[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) {
                value = value[assignment.upperBound...]
            } else {
                break
            }
        }'''
MODEL_GUARD = '''        guard !CredentialCatalog.unsafeModelInput(model, store: env.modelInputStore(), apiKey: savedKey) else {
            return (false, modelKeyWarning)
        }
'''
MODEL_PROBE_RESULT = '''        guard probe["ok"] as? Bool == true else {
            let reason = Self.probeReason(probe)'''
VERIFY_ECHO = '''                guard operations.set(hidden), let actual = operations.get(), actual.c_lflag & tcflag_t(ECHO) == 0 else {
                    _ = restoreLocked(write: write)
                    throw Unavailable()
                }
                write(prompt)'''

# (id label, failing check prefix, [(file, old, new), ...], selftest args)
BREAKS = [
    ("B1 the new-setup default left at GPT-6.1 Sol", "P1d GPT-6.2 Sol is the subscription default and first in the list", [(S + "ResponsesAdapter.swift",
        '    static let subscriptionDefaultModel = "gpt-6.2-sol"', '    static let subscriptionDefaultModel = "gpt-6.1-sol"')], PROVIDER),
    ("B2 the default left at GPT-6.1 Sol: an unset profile", "S2 with no stored subscription model the default is GPT-6.2 Sol", [(S + "ResponsesAdapter.swift",
        '    static let subscriptionDefaultModel = "gpt-6.2-sol"', '    static let subscriptionDefaultModel = "gpt-6.1-sol"')], PROVIDER),
    ("B3 the default is GPT-6.2 Astra", "P1d GPT-6.2 Sol is the subscription default and first in the list", [(S + "ResponsesAdapter.swift",
        '    static let subscriptionDefaultModel = "gpt-6.2-sol"', '    static let subscriptionDefaultModel = "gpt-6.2-astra"')], PROVIDER),
    ("B4 GPT-6.2 Sol missing from the low…max effort row", "P1d gpt-6.2-sol takes low…max only", [(S + "ResponsesAdapter.swift",
        EFFORT_ROW, EFFORT_ROW.replace('"gpt-6.1-sol", "gpt-6.2-sol", "gpt-6.2-astra"', '"gpt-6.1-sol", "gpt-6.2-astra"'))], PROVIDER),
    ("B5 GPT-6.2 Astra missing from the low…max effort row", "P1d gpt-6.2-astra takes low…max only", [(S + "ResponsesAdapter.swift",
        EFFORT_ROW, EFFORT_ROW.replace('"gpt-6.1-sol", "gpt-6.2-sol", "gpt-6.2-astra"', '"gpt-6.1-sol", "gpt-6.2-sol"'))], PROVIDER),
    ("B6 the effort row matches by loose prefix", "P1d a model that only looks like GPT-6.2 Sol / Astra keeps the common list", [(S + "ResponsesAdapter.swift",
        EFFORT_ROW, EFFORT_ROW.replace('model == $0 || model.hasPrefix($0 + "-20")', 'model.hasPrefix($0)'))], PROVIDER),
    ("B7 the new models put in the none…max row (none would be sent and refused)", "P1d gpt-6.2-sol: a stored none/minimal becomes low", [(S + "ResponsesAdapter.swift",
        EFFORT_ROW + '\n        }\n        if ["gpt-6-sol", "gpt-6-luna",',
        EFFORT_ROW.replace('"gpt-6.1-sol", "gpt-6.2-sol", "gpt-6.2-astra"', '"gpt-6.1-sol"') + '\n        }\n        if ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6-sol", "gpt-6-luna",')], PROVIDER),
    ("B8 an older model's effort list changed with the row", "P1d every older catalog model keeps its 0.2.70 effort list", [(S + "ResponsesAdapter.swift",
        EFFORT_ROW, EFFORT_ROW.replace('"gpt-6-astra", "gpt-6.1-sol", "gpt-6.2-sol"', '"gpt-6-astra", "gpt-6-sol", "gpt-6.1-sol", "gpt-6.2-sol"'))], PROVIDER),
    ("B9 /model no longer turns none into low", "S2 /model gpt-6.2-sol on the subscription with effort 'none'", [(S + "ResponsesAdapter.swift",
        '        if ["none", "minimal"].contains(raw), allowed.contains("low") { return "low" }', '        if ["minimal"].contains(raw), allowed.contains("low") { return "low" }')], PROVIDER),
    ("B10 /model repairs the effort silently", "S2 /model gpt-6.2-astra on the subscription with effort 'none'", [(S + "ConversationManager+ModelCommands.swift",
        '''                note += compatible.map { " Reasoning effort \\"\\(effort)\\" isn't available on \\(stored); set to \\($0)." }
                    ?? " Reasoning effort \\"\\(effort)\\" isn't available on \\(stored); cleared (endpoint default)."
            }
        }
        // Phone polish §1.4, enforcement point 3''',
        '''            }
        }
        // Phone polish §1.4, enforcement point 3''')], PROVIDER),
    ("B10b /model and /effort say done although nothing was saved", "P3 /model and /effort say so", [(S + "ConversationManager+ModelCommands.swift",
        '            try? await sendText("✖ Could not save the change: \\(error.localizedDescription)")\n            return false\n', '            return true\n')], PROVIDER),
    # 0.2.80: the list is the latest of each family; the older ids are known, not listed.
    ("B11 list order: Astra before Sol", "chatgpt list (0.2.80): exactly the latest of each family", [(S + "ResponsesAdapter.swift",
        '        ("gpt-6.2-sol", "GPT-6.2 Sol"),\n        ("gpt-6.3-astra", "GPT-6.3 Astra"),', '        ("gpt-6.3-astra", "GPT-6.3 Astra"),\n        ("gpt-6.2-sol", "GPT-6.2 Sol"),')], TELEGRAM),
    ("B12 GPT-6.3 Astra missing from the list", "model menu (ChatGPT, 0.2.80): exactly the latest of each family", [(S + "ResponsesAdapter.swift",
        '        ("gpt-6.3-astra", "GPT-6.3 Astra"),\n', '')], TELEGRAM),
    ("B13 a listed model dropped from the list", "chatgpt list (0.2.80): exactly the latest of each family", [(S + "ResponsesAdapter.swift",
        '        ("gpt-6-luna", "GPT-6 Luna"),\n', '')], TELEGRAM),
    ("B13b a retired model no longer known", "chatgpt list: the seven older ids stay known", [(S + "ResponsesAdapter.swift",
        '        ("gpt-6.1-sol", "GPT-6.1 Sol"),\n', '')], TELEGRAM),
    ("B14 settings page picker lacks GPT-6.3 Astra", "chatgpt list: settings.html picker matches the Swift list", [(Q + "settings.html",
        '<option value="gpt-6.3-astra">GPT-6.3 Astra</option>', '')], TELEGRAM),
    ("B15 settings page effort rule lacks GPT-6.3 Astra", "chatgpt efforts: settings.js offers gpt-6.3-astra exactly", [(Q + "settings.js",
        " || /^gpt-6\\.3-astra(?:-20.*)?$/.test(model)) return", ") return")], TELEGRAM),
    ("B16 settings page effort rule lacks GPT-6.1 Terra (and its none)", "chatgpt efforts: settings.js offers gpt-6.1-terra exactly", [(Q + "settings.js",
        " || /^gpt-6\\.1-terra(?:-20.*)?$/.test(model)) return", ") return")], TELEGRAM),
    ("B17 the menu page still recommends GPT-6.1 Sol", "chatgpt list: menu.js recommends the new-setup default by name", [(Q + "menu.js",
        "T('Model — GPT-6.2 Sol is recommended. Not every plan includes every model.', 'Modello: consigliato GPT-6.2 Sol.",
        "T('Model — GPT-6.1 Sol is recommended. Not every plan includes every model.', 'Modello: consigliato GPT-6.1 Sol.")], TELEGRAM),
    ("B18 the Italian sentence recommends another model", "chatgpt list: menu.js recommends the new-setup default by name", [(Q + "menu.js",
        "'Modello: consigliato GPT-6.2 Sol. Non tutti i piani includono tutti i modelli.'", "'Modello: consigliato GPT-6.1 Sol. Non tutti i piani includono tutti i modelli.'")], TELEGRAM),
    ("B19 the menu page marks no model as recommended", "the ChatGPT model list (0.2.80): the latest of each family, GPT-6.2 Sol (the only recommended one)", [(CLI + "Menu/MenuWorkflow.swift",
        '["id": $0.id, "label": $0.label, "recommended": $0.id == ResponsesAdapter.subscriptionDefaultModel] as [String: Any]',
        '["id": $0.id, "label": $0.label, "recommended": $0.id == "gpt-6.1-sol"] as [String: Any]')], MENU),
    ("B20 the menu sign-in default left at GPT-6.1 Sol", "after sign-in ChatGPT is selected with GPT-6.2 Sol", [(S + "ResponsesAdapter.swift",
        '    static let subscriptionDefaultModel = "gpt-6.2-sol"', '    static let subscriptionDefaultModel = "gpt-6.1-sol"')], MENU),
    ("B21 the menu offers the new models no Maximum", "ChatGPT (0.2.71): GPT-6.2 Sol and GPT-6.2 Astra offer Light to Maximum", [(CLI + "Menu/MenuWorkflow.swift",
        '            return (base + ["xhigh", "max"]).filter(allowed.contains)', '            return (base + ["xhigh"]).filter(allowed.contains)')], MENU),
    ("B22 Astra priced at GPT-6 Astra's rates", "G rates: GPT-6.2 Astra $8 / $40", [(S + "ResearchSpend.swift",
        '        ("gpt-6.2-astra", 8.0, 40.0),', '        ("gpt-6.2-astra", 10.0, 50.0),')], GP),
    ("B23 Sol has no rate row (priced as an unknown model)", "G rates: GPT-6.2 Astra $8 / $40, GPT-6.2 Sol $2 / $10", [(S + "ResearchSpend.swift",
        '        ("gpt-6.2-sol", 2.0, 10.0),\n', '')], GP),
    ("B24 a new rate row shadows an older family", "G rates: the older rows are unchanged and no row shadows another", [(S + "ResearchSpend.swift",
        '        ("gpt-6.2-astra", 8.0, 40.0),', '        ("gpt-6", 8.0, 40.0),')], GP),
    ("B25 the version parser stops at a minor version", "G matcher accepts gpt-6.2-sol", [(S + "CodexPatch/GPTEditing.swift",
        '        return next == "." || next == "-" || next == ":"', '        return next == "-" || next == ":"')], GP),
    ("B26 the provider prefix is not stripped", "G matcher accepts openai/gpt-6.2-astra", [(S + "CodexPatch/GPTEditing.swift",
        '        guard let slash = trimmed.lastIndex(of: "/") else { return trimmed }', '        guard let slash = trimmed.lastIndex(of: "/"), false else { return trimmed }')], GP),
    ("B27 the OpenAI key route is not freeform", "G gpt-6.2-sol on OpenAI key (api.openai.com Responses) → freeform", [(S + "CodexPatch/GPTEditing.swift",
        '    static let freeformHosts: Set<String> = ["openrouter.ai", "api.openai.com"]', '    static let freeformHosts: Set<String> = ["openrouter.ai"]')], GP),
    ("B28 OpenRouter chat gets the freeform form", "G gpt-6.2-astra on OpenRouter chat → JSON", [(S + "CodexPatch/GPTEditing.swift",
        '        guard context.wireProtocol == .responses else { return .jsonOnly }', '        guard context.wireProtocol == .responses else { return .freeformVerified }')], GP),
    ("B29 the Sign in with ChatGPT route is not freeform", "G gpt-6.2-sol on Sign in with ChatGPT route → freeform", [(S + "CodexPatch/GPTEditing.swift",
        '        if context.siwc != nil || context.siwcFailure != nil { return .freeformVerified }', '        if context.siwc != nil || context.siwcFailure != nil { return .jsonOnly }')], GP),
    ("B30 the legacy ChatGPT route is not freeform", "G gpt-6.2-astra on legacy ChatGPT route at its pinned endpoint → freeform", [(S + "CodexPatch/GPTEditing.swift",
        '            return context.endpoint == SubscriptionEndpoint.inference ? .freeformVerified : .jsonOnly', '            return .jsonOnly')], GP),
    ("B31 a refused effort reaches the wire (OpenAI key)", "G gpt-6.2-sol: effort none is refused before sending", [(S + "ResponsesAdapter.swift",
        '''            guard Self.allowedEfforts(model: context.model).contains(effort) else {
                throw ResponsesFailure.unsupported("reasoning effort \\(effort) for \\(context.model); use /effort off or a supported value")
            }
            body["reasoning"] = .object(["effort": .string(effort)])
        }
        if let maxOutputTokens''',
        '''            body["reasoning"] = .object(["effort": .string(effort)])
        }
        if let maxOutputTokens''')], GP),
    ("B32 max is rewritten on the way out", "G gpt-6.2-astra: effort max is sent verbatim", [(S + "ResponsesAdapter.swift",
        '''            body["reasoning"] = .object(["effort": .string(effort)])
        }
        if let maxOutputTokens''',
        '''            body["reasoning"] = .object(["effort": .string(effort == "max" ? "xhigh" : effort)])
        }
        if let maxOutputTokens''')], GP),
    ("B33 the grammar tool is not sent on the OpenAI key route", "G gpt-6.2-sol OpenAI key request: model verbatim, effort max verbatim, Codex grammar tool", [(S + "ResponsesAdapter.swift",
        '                if context.editing.form == .freeform, tool.function.name == "apply_patch" { return GPTFreeform.customToolEntry() }\n                let parameters = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(tool.function.parameters))\n                return .object(["type": .string("function"), "name": .string(tool.function.name),\n                    "description": .string(MarkerNeutralizer.escape(tool.function.description)),',
        '                let parameters = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(tool.function.parameters))\n                return .object(["type": .string("function"), "name": .string(tool.function.name),\n                    "description": .string(MarkerNeutralizer.escape(tool.function.description)),')], GP),
    ("B34 a refused effort reaches the wire (Sign in with ChatGPT)", "gpt-patch: gpt-6.2-sol on Sign in with ChatGPT: effort none is refused before anything is sent", [(S + "SIWC/ResponsesAdapter+SIWC.swift",
        '''            guard Self.allowedEfforts(model: context.model).contains(effort) else {
                throw ResponsesFailure.unsupported("reasoning effort \\(effort) for \\(context.model); use /effort off or a supported value")
            }
            body["reasoning"] = .object(["effort": .string(effort)])''',
        '''            body["reasoning"] = .object(["effort": .string(effort)])''')], SIWC),
    ("B35 the grammar tool leaves the namespace slot (Sign in with ChatGPT)", "gpt-patch: gpt-6.2-astra on Sign in with ChatGPT: freeform run, model and effort max verbatim", [(S + "CodexPatch/GPTEditing.swift",
        '        if context.siwc != nil || context.siwcFailure != nil { return .freeformVerified }', '        if context.siwc != nil || context.siwcFailure != nil { return .jsonOnly }')], SIWC),
    ("B36 the Sol preset has no host", "W62 the GPT presets: keys, ids, labels and the OpenAI host", [(S + "OpenRouterPresets.swift",
        '        Preset(key: "sol62", id: "openai/gpt-6.2-sol", label: "GPT-6.2 Sol",\n               autoHost: "openai", autoHostName: "OpenAI"),',
        '        Preset(key: "sol62", id: "openai/gpt-6.2-sol", label: "GPT-6.2 Sol",\n               autoHost: nil, autoHostName: nil),')], PIN),
    ("B37 the Astra preset has no host: nothing pinned on a first pick", "W62 openai/gpt-6.2-astra: a first pick pins the OpenAI host", [(S + "OpenRouterPresets.swift",
        '        Preset(key: "astra62", id: "openai/gpt-6.2-astra", label: "GPT-6.2 Astra",\n               autoHost: "openai", autoHostName: "OpenAI"),',
        '        Preset(key: "astra62", id: "openai/gpt-6.2-astra", label: "GPT-6.2 Astra",\n               autoHost: nil, autoHostName: nil),')], PIN),
    ("B38 the Sol preset points at the Astra id", "W62 Telegram button bm1:r:sol62", [(S + "OpenRouterPresets.swift",
        '        Preset(key: "sol62", id: "openai/gpt-6.2-sol", label: "GPT-6.2 Sol",', '        Preset(key: "sol62", id: "openai/gpt-6.2-astra-x", label: "GPT-6.2 Sol",')], PIN),
    ("B39 an older preset's key changed", "W62 the five older presets keep their keys, ids, labels and hosts", [(S + "OpenRouterPresets.swift",
        '        Preset(key: "luna", id: "openai/gpt-6-luna", label: "GPT-6 Luna",', '        Preset(key: "luna6", id: "openai/gpt-6-luna", label: "GPT-6 Luna",')], PIN),
    ("B40 a GPT-6.2 preset becomes the setup default", "W62 the setup default is still the first preset", [(S + "OpenRouterPresets.swift",
        '    static let picker: [Preset] = [dsflash1214, dsflash1017]',
        '    static let picker: [Preset] = [Preset(key: "sol62first", id: "openai/gpt-6.2-sol-first", label: "GPT-6.2 Sol", autoHost: "openai", autoHostName: "OpenAI"), dsflash1214, dsflash1017]')], PIN),
    # B41/B42: with service-tier metadata present the tier is read from the
    # metadata itself, so dropping an alias only shows on a listing WITHOUT
    # that field (the tag's last segment is then the only tier signal).
    ("B41 the openai pin covers the Fast tier", "W62 today's listing without tier metadata", [(S + "OpenRouterProviderPin.swift",
        '    static let tierAliases: [String: String] = ["flex": "flex", "priority": "priority", "fast": "priority", "ultrafast": "ultrafast"]',
        '    static let tierAliases: [String: String] = ["flex": "flex"]')], PIN),
    ("B42 the Ultrafast tier is not known as a tier", "W62 today's listing without tier metadata", [(S + "OpenRouterProviderPin.swift",
        '    static let tierAliases: [String: String] = ["flex": "flex", "priority": "priority", "fast": "priority", "ultrafast": "ultrafast"]',
        '    static let tierAliases: [String: String] = ["flex": "flex", "priority": "priority", "fast": "priority"]')], PIN),
    ("B43 an upgrade pins the new presets on existing installs", "W62 openai/gpt-6.2-sol: the frozen upgrade rule gives no upgrade marker", [(S + "OpenRouterPinMap.swift",
        '        "deepseek/deepseek-v4.1-flash", "anthropic/claude-haiku-5.5", "openai/gpt-6-luna", "z-ai/glm-5.3-flash",',
        '        "deepseek/deepseek-v4.1-flash", "anthropic/claude-haiku-5.5", "openai/gpt-6-luna", "z-ai/glm-5.3-flash", "openai/gpt-6.2-sol",')], PIN),
    ("B44 the Telegram picker drops a preset row", "W62 the OpenRouter menu: two preset buttons, saved Sol and Other in order", [(S + "ConversationManager+ModelCommands.swift",
        '        OpenRouterPresets.choices(saved: OpenRouterPinMap.effectiveORModel(store)).map { preset in', '        OpenRouterPresets.choices(saved: OpenRouterPinMap.effectiveORModel(store)).dropLast().map { preset in')], PIN),

    # 0.2.83 Part B. Keep retired IDs valid and unique even in the broken table.
    ("P83-1 the undated Flash loses its historical callback key",
     "Z the two older DeepSeek snapshots keep their keys and Together host", [(PRESETS,
        'Preset(key: "default", id: "deepseek/deepseek-v4.1-flash",',
        'Preset(key: "flash", id: "deepseek/deepseek-v4.1-flash",')], PIN),
    ("P83-2 the picker order is reversed",
     "or-picker: only 1214 and 1017 in order, with their own hosts", [(PRESETS,
        '    static let picker: [Preset] = [dsflash1214, dsflash1017]',
        '    static let picker: [Preset] = [dsflash1017, dsflash1214]')], MENU),
    ("P83-3 choices drops the saved retired preset",
     "or-picker: only the saved retired choice is appended with its host", [(PRESETS,
        '        return picker + [preset]', '        return picker')], MENU),
    ("P83-4 only the two picker entries count as catalog models",
     "P83 Enter keeps anthropic/claude-haiku-5.5 directly and Other still recognizes it when typed", [(PRESETS,
        'static func isCatalogModel(_ id: String) -> Bool { preset(forModel: id) != nil }',
        'static func isCatalogModel(_ id: String) -> Bool { picker.contains { $0.id == id } }')], PIN),
    ("P83-5 setup still defaults to 1017",
     "W62 the setup default is still the first preset in the picker, followed by 1017", [(S + "ProviderProfiles.swift",
        '    static let openRouterSetupDefaultModel = "deepseek/deepseek-v4.1-flash-1214"',
        '    static let openRouterSetupDefaultModel = "deepseek/deepseek-v4.1-flash-1017"')], PIN),
    ("P83-6 the setup host ignores the first picker entry",
     "P83 setup uses the first picker entry and its host", [(PIN_RULES,
        '''    static let setupDefaultHost = OpenRouterPresets.picker.first!.autoHost!
    static let setupDefaultHostName = OpenRouterPresets.picker.first!.autoHostName!''',
        '''    static let setupDefaultHost = "together"
    static let setupDefaultHostName = "Together"''')], PIN),
    ("P83-7 skip the first automatic Fireworks pin for 1214",
     "P83 a first pick pins Fireworks when listed", [(PIN_RULES,
        '        guard flags.presetHostPin else { return .unchanged }  // row 10',
        '        guard flags.presetHostPin, preset.key != "dsflash1214" else { return .unchanged }  // row 10')], PIN),
    ("P83-8 migration pins an already saved 1214",
     "P83 upgrading with a previously custom 1214 creates no pending pin", [(S + "OpenRouterPinMap.swift",
        '        try OpenRouterPinMap.store(map, into: &store)  // m4',
        '''        if let model, model == "deepseek/deepseek-v4.1-flash-1214" {
            map.models[model] = Entry(hosts: ["fireworks"], by: .preset, at: timestamp(now))
        }
        try OpenRouterPinMap.store(map, into: &store)  // m4''')], PIN),

    # B4 needs both halves: the terminal sends the default and the receiver
    # lets that explicit request override a saved model. Either alone is masked.
    ("P83-9 resuming quick setup replaces the saved model with the setup default",
     "qs J: resuming with an environment key keeps anthropic/claude-haiku-5.5", [
        (CLI + "QuickSetup/QuickSetupTerminal.swift",
         '            let r = await act(["action": "provider_key", "profile": "openrouter", "key": key])',
         '            let r = await act(["action": "provider_key", "profile": "openrouter", "key": key, "model": MenuWorkflow.openRouterDefaultModel])'),
        (WORKFLOW, '        if let saved = savedOR {\n            model = saved',
                   '        if let saved = savedOR, requested.isEmpty {\n            model = saved')], QUICKSETUP),
    # The angle-bracket fixture needs unwrapping even with the separate
    # rejection of quotes, whitespace and assignment syntax still in place.
    ("P83-10 compare only the wrapped input against credentials",
     "settings: verify refuses credentials before probes or echo (en)", [(CREDENTIALS,
        UNWRAP, '        let value = input[...]')], QUICKSETUP),
    ("P83-11 ignore keys stored on named servers",
     "P83 wizard inactive server key under Other never echoes or stores a key as ordinary text and re-asks for each bad ID", [(CREDENTIALS,
        '        if ProviderServers.decode(store)?.contains(where: { $0.apiKey == value }) == true { return true }\n', '')], PIN),
    ("P83-12 the browser probes the submitted model before checking for credentials",
     "or-picker: credentials stop before any probe or echo (en)", [
        (WORKFLOW, MODEL_GUARD, ''),
        (WORKFLOW, MODEL_PROBE_RESULT, MODEL_GUARD + MODEL_PROBE_RESULT)], MENU),
    ("P83-13 R6 print the hidden prompt before verifying echo is off",
     "P83 hidden input stillEchoing verifies before prompting and restores before returning", [(CLI + "WizardIO.swift",
        VERIFY_ECHO, '''                guard operations.set(hidden) else {
                    _ = restoreLocked(write: write)
                    throw Unavailable()
                }
                write(prompt)
                guard let actual = operations.get(), actual.c_lflag & tcflag_t(ECHO) == 0 else {
                    _ = restoreLocked(write: write)
                    throw Unavailable()
                }''')], PIN),

    # The fixture labels include all scripted statuses, even unused replies.
    ("P83-14 classify HTTP 403 as a rejected key",
     "or-picker recovery vendor/previous [403, 200] uses the same key in exact probe order", [(RECOVERY,
        '        case 401: return .keyRejected', '        case 401, 403: return .keyRejected')], MENU),
    ("P83-15 keep probing after HTTP 429",
     "or-picker recovery vendor/previous [429] uses the same key in exact probe order", [(RECOVERY,
        '        case 402, 408, 429, 500...599: return .temporary',
        '        case 402, 408, 500...599: return .temporary')], MENU),
    ("P83-16 probe the saved picker model a second time",
     "or-picker recovery deepseek/deepseek-v4.1-flash-1214 [400, 200, 422] uses the same key in exact probe order", [(RECOVERY,
        '        var tried: Set<String> = [model]', '        var tried: Set<String> = []')], MENU),
    # Raising the cap alone cannot exercise a third fallback with a two-row picker.
    ("P83-17 probe a third fallback from the retired presets",
     "or-picker recovery vendor/previous [404, 404, 404] uses the same key in exact probe order", [(RECOVERY,
        '''        for preset in OpenRouterPresets.picker {
            guard result.decision == .tryCatalog, tried.count < 3 else { break }''',
        '''        for preset in OpenRouterPresets.known {
            guard result.decision == .tryCatalog, tried.count < 4 else { break }''')], MENU),
    ("P83-18 overwrite the original model with 1214 after fallback success",
     "or-picker recovery vendor/previous [404, 200] saves only the original choice with the picker", [(WORKFLOW,
        '        let result = try await saveProvider(lane, apiKey: key, model: model, baseURL: nil,',
        '        let result = try await saveProvider(lane, apiKey: key, model: unavailable ? Self.openRouterDefaultModel : model, baseURL: nil,')], MENU),
    ("P83-19 let error wording override the HTTP status",
     "or-picker R12 HTTP 404 auth wording → try_catalog at length 50", [(RECOVERY,
        '            decision = OpenRouterKeyRecovery.decision(ok: reply["ok"] as? Bool == true, status: status)',
        '            decision = detail.contains("Invalid API key") ? .keyRejected : OpenRouterKeyRecovery.decision(ok: reply["ok"] as? Bool == true, status: status)')], MENU),
    ("P83-20 the older settings form always shows the setup default",
     "settings: a missing OpenRouter key leaves the saved model in the form", [(SETTINGS,
        '                model = OpenRouterPinMap.effectiveORModel(env.loadStore()) ?? ProviderProfiles.openRouterSetupDefaultModel',
        '                model = ProviderProfiles.openRouterSetupDefaultModel')], QUICKSETUP),
]


def run(cmd, cwd, timeout=None, env=None):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)


def build(tree, scratch):
    r = run(["swift", "build", "--build-system", "native", *LINUX_JOBS, "--scratch-path", str(scratch)], tree, timeout=3600)
    if r.returncode != 0:
        raise RuntimeError("build failed:\n" + (r.stdout + r.stderr)[-3000:])
    out = run(["swift", "build", "--build-system", "native", "--scratch-path", str(scratch), "--show-bin-path"], tree).stdout.strip()
    return Path(out) / "briglia"


def private_link(binary):
    """A hard link (copy as fallback) under a private process name beside the
    binary, so the resource bundle next to it still resolves."""
    target = binary.parent / LINK_NAME
    try:
        target.unlink()
    except FileNotFoundError:
        pass
    try:
        os.link(binary, target)
    except OSError:
        shutil.copy2(binary, target)
    return target


def purge_prefs():
    if sys.platform != "darwin":
        return
    subprocess.run(["defaults", "delete", LINK_NAME], capture_output=True)
    try:
        (Path.home() / "Library/Preferences" / (LINK_NAME + ".plist")).unlink()
    except FileNotFoundError:
        pass


def selftest(binary, workdir, args):
    env = {k: v for k, v in os.environ.items() if not (k.startswith("BRIGLIA_") or k.startswith("ADA_"))}
    home = Path(workdir) / "home"
    for sub in (".config", ".local/share", "tmp"):
        (home / sub).mkdir(parents=True, exist_ok=True)
    env["HOME"] = str(home)
    env["CFFIXED_USER_HOME"] = str(home)
    env["XDG_CONFIG_HOME"] = str(home / ".config")
    env["XDG_DATA_HOME"] = str(home / ".local/share")
    env["TMPDIR"] = str(home / "tmp") + "/"
    try:
        return run([str(private_link(binary)), *args], workdir, timeout=1800, env=env)
    finally:
        purge_prefs()


def check_anchors():
    bad = 0
    for label, _, edits, _ in BREAKS:
        for rel, old, new in edits:
            n = (ROOT / rel).read_text().count(old)
            if n != 1 or old == new:
                bad += 1
                print(f"✖ anchor {label}: {rel}: found {n}: {old[:70]!r}")
    ids = [label.split()[0] for label, *_ in BREAKS]
    if len(set(ids)) != len(ids):
        bad += 1
        print("✖ duplicate break ids")
    print(f"{len(BREAKS)} breaks, {bad} bad anchor(s)")
    return 1 if bad else 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep-build")
    ap.add_argument("--only")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--dry-anchors", action="store_true")
    ap.add_argument("--tolerate", action="append", default=[], help="a failed check label (prefix) excused in the positive controls only")
    args = ap.parse_args()
    if args.dry_anchors:
        return check_anchors()
    work = Path(tempfile.mkdtemp(prefix="briglia-gpt62break-"))
    tree = work / "tree"
    tree.mkdir()
    for name in ("Package.swift", "Package.resolved"):
        shutil.copy2(ROOT / name, tree / name)
    shutil.copytree(ROOT / "TelegramConcierge", tree / "TelegramConcierge")
    shutil.copytree(ROOT / "BrigliaLink", tree / "BrigliaLink")   # Package.swift's second target
    scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = executed = 0
    try:
        binary = build(tree, scratch)
        for control in CONTROLS:
            r = selftest(binary, work, control)
            ok = r.returncode == 0
            if not ok and args.tolerate:
                # A local run on a Mac whose live assistant holds its own keep-awake
                # assertion fails one real-system check on the unmodified copy too
                # (identical on the shipped release). Only listed labels are excused.
                failed = [l.strip()[1:].strip() for l in (r.stdout + r.stderr).splitlines() if l.strip().startswith("✖")]
                ok = bool(failed) and all(any(f.startswith(t) for t in args.tolerate) for f in failed)
                if ok:
                    print(f"  (tolerated on this machine: {failed})", flush=True)
            print(("✔" if ok else "✖") + f" positive control: the unmodified copy passes {' '.join(control[:1] + control[3:])}", flush=True)
            if not ok:
                print((r.stdout + r.stderr)[-3000:])
                return 1
        for label, prefix, edits, suite in BREAKS:
            if args.only and label.split()[0] not in args.only.split(","):
                continue
            originals = {}
            try:
                for rel, old, new in edits:
                    path = tree / rel
                    current = path.read_text()
                    if current.count(old) != 1:
                        raise RuntimeError(f"break anchor moved: {label}: {rel}: {old[:80]!r} (found {current.count(old)})")
                    originals.setdefault(rel, current)
                    path.write_text(current.replace(old, new))
                binary = build(tree, scratch)
                r = selftest(binary, work, suite)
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
