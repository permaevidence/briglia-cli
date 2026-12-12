import ArgumentParser
import Foundation

/// Telegram inline-keyboard command menus (owner request 2026-09-07): the
/// callback payload codec and its bounds, the three menu builders and the
/// owner's button policy (OpenCode catalog + ChatGPT four, text-only
/// elsewhere), the wire shape of a keyboard send — and that a plain send is
/// unchanged — the callback_query decode, the pairing gate the tap path
/// reuses, and the ChatGPT list staying in step with the two browser pages.
/// Pure static checks — no storage, no network.
struct TelegramMenuSelftest: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__telegram-menu-selftest",
        abstract: "Internal: verify the Telegram inline-keyboard menus for /provider, /model and /effort.",
        shouldDisplay: false
    )

    func run() throws {
        var total = 0
        var failures = 0
        func check(_ label: String, _ ok: Bool, _ detail: String = "") {
            total += 1
            print("\(ok ? "✔" : "✖") \(label)\(ok || detail.isEmpty ? "" : " — \(detail)")")
            if !ok { failures += 1 }
        }
        typealias Menu = TelegramCommandMenu

        // ---- 1. Codec: round trip for every id a button can carry, bound
        // to its context (profile for models, profile+model hash for effort).
        let ctx = Menu.effortContext(profile: "opencode", model: "kimi-k3")
        var roundTrips: [Menu.Action] = ProviderProfiles.Profile.allCases.map { .provider($0.rawValue) }
        roundTrips += OpenCodeGo.choices.map { .model(profile: "opencode", id: $0.id) }
        roundTrips += ResponsesAdapter.subscriptionModelChoices.map { .model(profile: "chatgpt", id: $0.id) }
        roundTrips += ["none", "minimal", "low", "medium", "high", "xhigh", "max", "off"].map { .effort(context: ctx, level: $0) }
        roundTrips.append(.modelTyped)
        var bad: [String] = []
        for action in roundTrips {
            guard let data = Menu.encode(action) else { bad.append("\(action): unencodable"); continue }
            if data.utf8.count > Menu.maxDataBytes { bad.append("\(data): \(data.utf8.count) bytes") }
            if Menu.decode(data) != action { bad.append("\(data) → \(String(describing: Menu.decode(data)))") }
        }
        check("codec: every catalog action round-trips within 64 bytes (\(roundTrips.count))", bad.isEmpty, bad.joined(separator: "; "))
        check("codec: payload shapes bm1:p:<profile>, bm1:m:<profile>:<id>, bm1:m:?, bm1:e:<context>:<level>",
              Menu.encode(.provider("opencode")) == "bm1:p:opencode"
              && Menu.encode(.model(profile: "opencode", id: "kimi-k3")) == "bm1:m:opencode:kimi-k3"
              && Menu.encode(.modelTyped) == "bm1:m:?"
              && Menu.encode(.effort(context: ctx, level: "high")) == "bm1:e:\(ctx):high")
        check("codec: the longest catalog model + effort payloads stay under the cap",
              (Menu.encode(.model(profile: "opencode", id: "deepseek-v4-flash-vision-exp"))?.utf8.count ?? 99) <= 64
              && (Menu.encode(.effort(context: ctx, level: "minimal"))?.utf8.count ?? 99) <= 64)

        check("effort context: 8 lowercase hex, deterministic, differs by profile and by model",
              Menu.isValidContext(ctx) && ctx == Menu.effortContext(profile: "opencode", model: "kimi-k3")
              && ctx != Menu.effortContext(profile: "custom", model: "kimi-k3")
              && ctx != Menu.effortContext(profile: "opencode", model: "glm-5.3-flash")
              && Menu.isValidContext(Menu.effortContext(profile: "custom", model: "meta-llama/Llama-4 Maverick")))

        let rejected = ["", "bm1", "bm1:e", "bm1:e:", "bm0:e:\(ctx):high", "BM1:e:\(ctx):high", "bm1:x:\(ctx):high",
                        "bm1:e:\(ctx):hi gh", "bm1:e:\(ctx):/stop", "bm1:e:high", "bm1:e:zz:high", "bm1:e:1234567:high",
                        "bm1:e:ABCDEF01:high", "bm1:e:\(ctx):high:extra",
                        "bm1:m:opencode:" + String(repeating: "a", count: Menu.maxArgumentLength + 1),
                        "bm1:m:opencode:glm;rm", "bm1:m:Open Code:kimi-k3", "bm1:m:opencode", "bm1:m:?:kimi-k3",
                        "bm1:p:opencode:extra", "bm1:p:Open Code", "bm1:e:" + String(repeating: "x", count: 70)]
        let accepted = rejected.filter { Menu.decode($0) != nil }
        check("codec: malformed, unbound (pre-context), foreign-version, whitespace, shell-ish, bad-context and oversized payloads decode to nil",
              accepted.isEmpty, accepted.joined(separator: " | "))
        check("codec: unencodable arguments are refused at build time",
              Menu.encode(.model(profile: "opencode", id: "has space")) == nil
              && Menu.encode(.effort(context: "nothex", level: "high")) == nil
              && Menu.encode(.effort(context: ctx, level: "")) == nil
              && Menu.encode(.model(profile: "opencode", id: String(repeating: "m", count: 60))) == nil)

        check("commandText: taps map to the exact typed commands (context stripped), the typed-model button to none",
              Menu.commandText(for: .provider("chatgpt")) == "/provider chatgpt"
              && Menu.commandText(for: .model(profile: "opencode", id: "glm-5.3-flash")) == "/model glm-5.3-flash"
              && Menu.commandText(for: .effort(context: ctx, level: "off")) == "/effort off"
              && Menu.commandText(for: .modelTyped) == nil)

        // ---- 2. /provider menu: configured profiles only, active ticked.
        let status = ["• opencode — ACTIVE", "• chatgpt — subscription"]
        let providerMenu = Menu.providerMenu(statusLines: status, configured: [
            .init(id: "opencode", displayName: "OpenCode Go", active: true),
            .init(id: "chatgpt", displayName: "ChatGPT subscription", active: false),
            .init(id: "openrouter", displayName: "OpenRouter", active: false),
        ])
        check("provider menu: two buttons per row, active profile ticked, payloads carry the profile ids",
              providerMenu.rows.map { $0.map(\.label) } == [["✓ OpenCode Go", "ChatGPT subscription"], ["OpenRouter"]]
              && providerMenu.rows.flatMap { $0 }.map(\.data) == ["bm1:p:opencode", "bm1:p:chatgpt", "bm1:p:openrouter"],
              "\(providerMenu.rows)")
        check("provider menu: text keeps the status listing and the typed-command hint",
              status.allSatisfy { providerMenu.text.contains($0) } && providerMenu.text.contains("/provider <name>"))
        check("provider menu: nothing configured → no keyboard (plain text)",
              Menu.providerMenu(statusLines: status, configured: []).rows.isEmpty
              && Menu.keyboard(for: Menu.providerMenu(statusLines: status, configured: [])) == nil)

        // ---- 3. /model menu: OpenCode catalog in catalog order + typed button,
        // every button bound to the profile; ChatGPT exactly the owner's six.
        let opencodeChoices = OpenCodeGo.choices.map { Menu.ModelChoice(id: $0.id, label: $0.label, textOnly: $0.textOnly) }
        let ocMenu = Menu.modelMenu(catalog: .opencode(opencodeChoices), profile: "opencode", current: "kimi-k3")
        let ocData = ocMenu.rows.map { $0.map(\.data) }
        check("model menu (OpenCode): one row per catalog entry in catalog order, bound to the profile, then the typed-model button",
              ocData == OpenCodeGo.choices.map { ["bm1:m:opencode:\($0.id)"] } + [["bm1:m:?"]], "\(ocData)")
        let kimiRow = ocMenu.rows.first { $0.first?.data == "bm1:m:opencode:kimi-k3" }?.first
        let lunaRow = ocMenu.rows.first { $0.first?.data == "bm1:m:opencode:gpt-5.6-luna" }?.first
        // Luna is vision-capable since v0.2.31 (Responses API), so no curated
        // entry carries the tag; a synthetic text-only catalog keeps the
        // tagging rule under test.
        let taggedMenu = Menu.modelMenu(catalog: .opencode([Menu.ModelChoice(id: "text-model", label: "Text Model", textOnly: true)]), profile: "opencode", current: "kimi-k3")
        check("model menu (OpenCode): active model ticked, text-only models tagged, typed button last",
              kimiRow?.label == "✓ Kimi K3" && lunaRow?.label == "GPT 5.6 Luna"
              && taggedMenu.rows.first?.first?.label == "Text Model · text-only"
              && ocMenu.rows.last?.first?.label == "Type a model name…" && ocMenu.text.contains("Current model: kimi-k3"))
        let gptMenu = Menu.modelMenu(catalog: .chatgpt, profile: "chatgpt", current: "gpt-6.3-astra")
        check("model menu (ChatGPT, 0.2.80): exactly the latest of each family, GPT-6.2 Sol, GPT-6.3 Astra, GPT-6.1 Terra, GPT-6 Luna, bound to chatgpt + typed button",
              gptMenu.rows.map { $0.map(\.data) } == [["bm1:m:chatgpt:gpt-6.2-sol"], ["bm1:m:chatgpt:gpt-6.3-astra"], ["bm1:m:chatgpt:gpt-6.1-terra"], ["bm1:m:chatgpt:gpt-6-luna"], ["bm1:m:?"]]
              && gptMenu.rows[0].first?.label == "GPT-6.2 Sol" && gptMenu.rows[1].first?.label == "✓ GPT-6.3 Astra"
              && gptMenu.rows[2].first?.label == "GPT-6.1 Terra" && gptMenu.rows[3].first?.label == "GPT-6 Luna", "\(gptMenu.rows.map { $0.map(\.label) })")
        // A saved retired model: no button for it, nothing ticked; the text
        // names it, and its button data (an older message) still decodes.
        let retiredMenu = Menu.modelMenu(catalog: .chatgpt, profile: "chatgpt", current: "gpt-6-astra")
        let retiredData = "bm1:m:chatgpt:gpt-6.2-astra"
        check("model menu (ChatGPT): a saved retired model is named in the text, has no button and ticks nothing; an older retired button still decodes to its /model",
              retiredMenu.rows.count == 5 && !retiredMenu.rows.contains { $0.first?.label.hasPrefix("✓ ") == true }
              && retiredMenu.text.contains("gpt-6-astra") && Menu.decode(retiredData) == .model(profile: "chatgpt", id: "gpt-6.2-astra")
              && Menu.decode(retiredData).flatMap { Menu.commandText(for: $0) } == "/model gpt-6.2-astra", retiredMenu.text)
        // 0.2.80: Terra's effort menu offers none too.
        let terraEffort = Menu.effortMenu(levels: ResponsesAdapter.allowedEfforts(model: "gpt-6.1-terra"),
                                          context: Menu.effortContext(profile: "chatgpt", model: "gpt-6.1-terra"), current: "high",
                                          currentDescription: "high", offAllowed: true).rows.flatMap { $0 }.map(\.label)
        check("effort menu (gpt-6.1-terra): none, low, medium, high, xhigh and max; not minimal",
              ["none", "low", "medium", "xhigh", "max"].allSatisfy { terraEffort.contains($0) } && terraEffort.contains("✓ high") && !terraEffort.contains("minimal"),
              "\(terraEffort)")
        // 0.2.71/0.2.80: the listed Sol and Astra buttons round-trip to the
        // typed command, and their effort menus offer exactly what they accept.
        for id in ["gpt-6.2-sol", "gpt-6.3-astra"] {
            let data = Menu.encode(.model(profile: "chatgpt", id: id)) ?? ""
            check("model menu (ChatGPT): the \(id) button round-trips to /model \(id)",
                  data == "bm1:m:chatgpt:\(id)" && data.utf8.count <= 64
                  && Menu.decode(data) == .model(profile: "chatgpt", id: id)
                  && Menu.decode(data).flatMap { Menu.commandText(for: $0) } == "/model \(id)")
            let ticked = Menu.modelMenu(catalog: .chatgpt, profile: "chatgpt", current: id)
            check("model menu (ChatGPT): \(id) is ticked when it is the current model, and only it",
                  ticked.rows.filter { $0.first?.label.hasPrefix("✓ ") == true }.map { $0.first?.data } == [data])
            let effort = Menu.effortMenu(levels: ResponsesAdapter.allowedEfforts(model: id),
                                         context: Menu.effortContext(profile: "chatgpt", model: id), current: "high",
                                         currentDescription: "high", offAllowed: true)
            let labels = effort.rows.flatMap { $0 }.map(\.label)
            check("effort menu (\(id)): low, medium, high, xhigh and max are offered; none and minimal are not",
                  ["low", "medium", "xhigh", "max"].allSatisfy { level in labels.contains { $0 == level || $0 == "✓ " + level } }
                  && labels.contains("✓ high")
                  && !labels.contains { $0 == "none" || $0 == "minimal" || $0 == "✓ none" || $0 == "✓ minimal" }, "\(labels)")
        }
        check("model menu: keeps the typed-command hint for users who prefer typing",
              ocMenu.text.contains("/model <model-id>") && gptMenu.text.contains("/model <model-id>"))

        // ---- 4. /effort menu: provider's levels three per row, off row only
        // where /effort off is accepted, current ticked (off when unset),
        // every button bound to the context.
        let astra = ResponsesAdapter.allowedEfforts(model: "gpt-6-astra")
        let astraCtx = Menu.effortContext(profile: "chatgpt", model: "gpt-6-astra")
        let astraMenu = Menu.effortMenu(levels: astra, context: astraCtx, current: "high", currentDescription: "high", offAllowed: true)
        check("effort menu (Astra): low…max in three-per-row chunks + the endpoint-default row, all bound to the context",
              astraMenu.rows.map { $0.map(\.data) } == [["bm1:e:\(astraCtx):low", "bm1:e:\(astraCtx):medium", "bm1:e:\(astraCtx):high"], ["bm1:e:\(astraCtx):xhigh", "bm1:e:\(astraCtx):max"], ["bm1:e:\(astraCtx):off"]]
              && astraMenu.rows[0][2].label == "✓ high" && astraMenu.rows[2][0].label == "Endpoint default (off)",
              "\(astraMenu.rows)")
        let chatLevels = ["minimal", "low", "medium", "high", "xhigh"]
        let orMenu = Menu.effortMenu(levels: chatLevels, context: ctx, current: "", currentDescription: "high (default)", offAllowed: false)
        check("effort menu (OpenRouter): no off row, nothing ticked when unset",
              orMenu.rows.flatMap { $0 }.map(\.data) == chatLevels.map { "bm1:e:\(ctx):\($0)" }
              && !orMenu.rows.flatMap { $0 }.contains { $0.label.hasPrefix("✓") } && !orMenu.text.contains("/effort off"))
        let unsetOff = Menu.effortMenu(levels: chatLevels, context: ctx, current: "", currentDescription: "not sent (endpoint default)", offAllowed: true)
        check("effort menu (custom, unset): the endpoint-default row is the ticked one",
              unsetOff.rows.last?.first?.label == "✓ Endpoint default (off)")

        // ---- 5. Wire shape: keyboard send carries reply_markup; a plain send
        // encodes exactly the pre-keyboard body (no reply_markup key at all).
        let encoder = JSONEncoder()
        func json(_ data: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:] }
        let plain = json(try encoder.encode(TelegramSendMessageRequest(chatId: 7, text: "hi", parseMode: nil, replyMarkup: nil)))
        check("wire: plain sendMessage body has exactly chat_id + text",
              Set(plain.keys) == ["chat_id", "text"], "\(plain.keys.sorted())")
        let withKeyboard = json(try encoder.encode(TelegramSendMessageRequest(
            chatId: 7, text: "menu", parseMode: nil, replyMarkup: Menu.keyboard(for: astraMenu))))
        let markup = withKeyboard["reply_markup"] as? [String: Any]
        let rows = markup?["inline_keyboard"] as? [[[String: Any]]]
        check("wire: keyboard send carries reply_markup.inline_keyboard rows with text + callback_data",
              rows?.count == 3 && rows?[0].count == 3
              && rows?[0][0]["text"] as? String == "low" && rows?[0][0]["callback_data"] as? String == "bm1:e:\(astraCtx):low",
              "\(withKeyboard)")
        let answer = json(try encoder.encode(TelegramAnswerCallbackQueryRequest(callbackQueryId: "cq1", text: nil, showAlert: nil)))
        check("wire: a plain answerCallbackQuery carries only callback_query_id", Set(answer.keys) == ["callback_query_id"])
        let edit = json(try encoder.encode(TelegramEditMessageTextRequest(chatId: 7, messageId: 3, text: "frozen")))
        check("wire: editMessageText carries chat_id, message_id, text and NO reply_markup (keyboard removed)",
              Set(edit.keys) == ["chat_id", "message_id", "text"])

        // ---- 6. Decode: a callback_query update, an inaccessible-message
        // form, and a message update still decoding with callbackQuery nil.
        let decoder = JSONDecoder()
        let tap = """
        {"update_id": 501, "callback_query": {"id": "4382", "from": {"id": 12345, "is_bot": false, "first_name": "M"},
         "message": {"message_id": 77, "date": 1, "text": "Providers", "chat": {"id": 12345, "type": "private"}},
         "chat_instance": "-1", "data": "bm1:m:chatgpt:gpt-6-astra"}}
        """
        let tapUpdate = try? decoder.decode(TelegramUpdate.self, from: Data(tap.utf8))
        check("decode: callback_query update yields id, sender, menu message and data",
              tapUpdate?.message == nil && tapUpdate?.callbackQuery?.id == "4382"
              && tapUpdate?.callbackQuery?.from.id == 12345 && tapUpdate?.callbackQuery?.message?.messageId == 77
              && tapUpdate?.callbackQuery?.message?.text == "Providers" && tapUpdate?.callbackQuery?.data == "bm1:m:chatgpt:gpt-6-astra")
        let inaccessible = """
        {"update_id": 502, "callback_query": {"id": "9", "from": {"id": 12345, "is_bot": false, "first_name": "M"},
         "message": {"message_id": 78, "date": 0, "chat": {"id": 12345, "type": "private"}}, "chat_instance": "-1", "data": "bm1:m:?"}}
        """
        let inaccessibleUpdate = try? decoder.decode(TelegramUpdate.self, from: Data(inaccessible.utf8))
        check("decode: Bot API 7 inaccessible-message form (date 0, no text) still decodes",
              inaccessibleUpdate?.callbackQuery?.message?.messageId == 78 && inaccessibleUpdate?.callbackQuery?.message?.text == nil)
        let plainMessage = """
        {"update_id": 503, "message": {"message_id": 5, "date": 1, "text": "/effort", "chat": {"id": 12345, "type": "private"},
         "from": {"id": 12345, "is_bot": false, "first_name": "M"}}}
        """
        let messageUpdate = try? decoder.decode(TelegramUpdate.self, from: Data(plainMessage.utf8))
        check("decode: message update unchanged — callbackQuery nil, text intact",
              messageUpdate?.callbackQuery == nil && messageUpdate?.message?.text == "/effort")

        // ---- 7. The tap path reuses the fail-closed pairing gate: paired
        // private chat AND paired sender; anything else is dropped.
        check("gate: paired sender in the paired private chat is accepted",
              TelegramPairing.acceptsPolledMessage(chatId: 12345, chatType: "private", fromId: 12345, pairedChatId: 12345))
        check("gate: foreign sender, group chat, no sender and unpaired install are all refused",
              !TelegramPairing.acceptsPolledMessage(chatId: 12345, chatType: "private", fromId: 999, pairedChatId: 12345)
              && !TelegramPairing.acceptsPolledMessage(chatId: 12345, chatType: "group", fromId: 12345, pairedChatId: 12345)
              && !TelegramPairing.acceptsPolledMessage(chatId: 12345, chatType: "private", fromId: nil, pairedChatId: 12345)
              && !TelegramPairing.acceptsPolledMessage(chatId: 12345, chatType: "private", fromId: 12345, pairedChatId: nil))

        // ---- 8. The ChatGPT list is one source: the browser settings picker
        // must list exactly these ids, in this order, plus "custom".
        let expected = ResponsesAdapter.subscriptionModelChoices.map(\.id)
        check("chatgpt list (0.2.80): exactly the latest of each family, in order: GPT-6.2 Sol (the default), GPT-6.3 Astra, GPT-6.1 Terra, GPT-6 Luna",
              expected == ["gpt-6.2-sol", "gpt-6.3-astra", "gpt-6.1-terra", "gpt-6-luna"])
        check("chatgpt list: the seven older ids stay known (labels, a kept saved choice), not listed",
              ResponsesAdapter.subscriptionRetiredModels.map(\.id) == ["gpt-6.2-astra", "gpt-6.1-sol", "gpt-6-sol", "gpt-6-astra", "gpt-5.6-luna", "gpt-5.6-terra", "gpt-5.6-sol"]
              && ResponsesAdapter.subscriptionLabel("gpt-6-astra") == "GPT-6 Astra"
              && ResponsesAdapter.subscriptionPickerChoices(saved: "gpt-6-astra").map(\.id) == expected + ["gpt-6-astra"]
              && ResponsesAdapter.subscriptionPickerChoices(saved: "gpt-6.3-astra").map(\.id) == expected
              && ResponsesAdapter.subscriptionPickerChoices(saved: "custom-model").map(\.id) == expected)
        if let quickSetup = Bundle.module.resourceURL?.appendingPathComponent("QuickSetup", isDirectory: true) {
            for page in ["settings.html"] {
                let html = (try? String(contentsOf: quickSetup.appendingPathComponent(page), encoding: .utf8)) ?? ""
                let options = Self.subscriptionPickerOptions(in: html)
                check("chatgpt list: \(page) picker matches the Swift list (+ custom)",
                      options == expected + ["custom"], "\(options)")
            }
            // 0.2.71: the settings page computes the effort list itself
            // (settings.js `subscriptionEfforts`); it must agree with
            // ResponsesAdapter.allowedEfforts for every catalog model and
            // for an unknown one.
            let js = (try? String(contentsOf: quickSetup.appendingPathComponent("settings.js"), encoding: .utf8)) ?? ""
            let rules = Self.settingsEffortRules(in: js)
            check("chatgpt efforts: settings.js effort rules are readable (two model rules and the fallback)",
                  rules.count == 3 && rules.last?.patterns.isEmpty == true, "\(rules.count)")
            for model in ResponsesAdapter.subscriptionKnownModels.map(\.id)
                + ["gpt-6.2-sol-2026-11-17", "gpt-6.2-astra-2026-11-17", "gpt-6.3-astra-2026-12-11", "gpt-6.1-terra-2026-12-11", "gpt-9-unknown"] {
                let page = Self.settingsEfforts(model, rules: rules)
                check("chatgpt efforts: settings.js offers \(model) exactly the efforts the adapter accepts",
                      page == ResponsesAdapter.allowedEfforts(model: model), "\(page ?? [])")
            }
            // 0.2.71: the menu page's one sentence naming the recommended
            // model (English and Italian) names the new-setup default.
            let menuJS = (try? String(contentsOf: quickSetup.appendingPathComponent("menu.js"), encoding: .utf8)) ?? ""
            let defaultLabel = ResponsesAdapter.subscriptionModelChoices.first { $0.id == ResponsesAdapter.subscriptionDefaultModel }?.label ?? "?"
            check("chatgpt list: menu.js recommends the new-setup default by name, in English and Italian, and no other model",
                  menuJS.contains("'Model — \(defaultLabel) is recommended. Not every plan includes every model.'")
                  && menuJS.contains("'Modello: consigliato \(defaultLabel). Non tutti i piani includono tutti i modelli.'")
                  && menuJS.components(separatedBy: " is recommended.").count == 2
                  && menuJS.components(separatedBy: "Modello: consigliato ").count == 2, defaultLabel)
        } else {
            check("chatgpt list: QuickSetup resources reachable", false)
        }

        // ---- 9a. /orprovider (0.2.30): codec, menu rows, context binding.
        let orCtx = Menu.effortContext(profile: "openrouter", model: "z-ai/glm-5.3-flash")
        check("orprovider codec: base slug round-trips bound to its context; 'off' is a slug",
              Menu.decode(Menu.encode(.orProvider(context: orCtx, slug: "z-ai")) ?? "") == .orProvider(context: orCtx, slug: "z-ai")
              && Menu.encode(.orProvider(context: orCtx, slug: "z-ai")) == "bm1:o:\(orCtx):z-ai"
              && Menu.commandText(for: .orProvider(context: orCtx, slug: "off")) == "/orprovider off"
              && Menu.commandText(for: .orProvider(context: orCtx, slug: "novita")) == "/orprovider novita")
        check("orprovider codec: a variant tag with a slash is typed-only; bad context/slug refused",
              Menu.encode(.orProvider(context: orCtx, slug: "deepinfra/turbo")) == nil
              && Menu.decode("bm1:o:\(orCtx):deep infra") == nil && Menu.decode("bm1:o:nothex1:z-ai") == nil
              && Menu.decode("bm1:o:\(orCtx)") == nil)
        let pinSample = [
            OpenRouterProviderPin.Endpoint(providerName: "Novita", tag: "novita/fp8", promptUSDPerM: 0.132, completionUSDPerM: 0.44, cacheReadUSDPerM: 0.0264, contextLength: 1048576, uptimeLast30m: 99.7, status: 0),
            OpenRouterProviderPin.Endpoint(providerName: "Z.AI", tag: "z-ai/fp8", promptUSDPerM: 0.15, completionUSDPerM: 0.5, cacheReadUSDPerM: 0.03, contextLength: 1048576, uptimeLast30m: 99.8, status: 0),
        ]
        let pinMenu = Menu.orProviderMenu(model: "z-ai/glm-5.3-flash", choices: pinSample, context: orCtx, pinned: ["z-ai"])
        check("orprovider menu: one row per host + Automatic, pinned host ticked, payloads bound to the context",
              pinMenu.rows.map { $0.map(\.data) } == [["bm1:o:\(orCtx):novita"], ["bm1:o:\(orCtx):z-ai"], ["bm1:o:\(orCtx):off"]]
              && pinMenu.rows[1].first?.label == "✓ Z.AI (z-ai) · $0.15/$0.5 per M · cache $0.03 · up 99.8%"
              && pinMenu.rows[0].first?.label == "Novita (novita) · $0.132/$0.44 per M · cache $0.0264 · up 99.7%"
              && pinMenu.rows[2].first?.label == "Automatic (OpenRouter routing)"
              && pinMenu.text.contains("Current OpenRouter host pin: z-ai"), "\(pinMenu.rows.map { $0.map(\.label) })")
        let pinMenuAuto = Menu.orProviderMenu(model: "m", choices: pinSample, context: orCtx, pinned: [])
        check("orprovider menu: automatic ticked when nothing is pinned",
              pinMenuAuto.rows.last?.first?.label == "✓ Automatic (OpenRouter routing)"
              && pinMenuAuto.text.contains("automatic routing"))

        // ---- 9. Frozen-menu text.
        check("frozen text: original menu + note; note alone when the menu text is unavailable",
              Menu.frozenText(original: "Menu", note: "▸ /effort high") == "Menu\n\n▸ /effort high"
              && Menu.frozenText(original: "", note: "n") == "n")

        print("\n\(total - failures)/\(total) checks passed")
        if failures > 0 { throw ExitCode.failure }
    }

    /// Option values of the `subscription-model-choice` <select>, in order.
    /// The effort rules of settings.js `subscriptionEfforts`, in order: each
    /// `if (/re/.test(model) || …) return [...]` line, then the final
    /// `return [...]` (no patterns). JavaScript regex literals of this
    /// simple shape mean the same to NSRegularExpression.
    static func settingsEffortRules(in js: String) -> [(patterns: [String], efforts: [String])] {
        guard let start = js.range(of: "function subscriptionEfforts(model) {"),
              let end = js.range(of: "\n  }", range: start.upperBound..<js.endIndex) else { return [] }
        var rules: [(patterns: [String], efforts: [String])] = []
        for line in js[start.upperBound..<end.lowerBound].split(separator: "\n") {
            guard let ret = line.range(of: "return ["), let close = line.range(of: "]", range: ret.upperBound..<line.endIndex) else { continue }
            let efforts = line[ret.upperBound..<close.lowerBound].split(separator: ",")
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " '")) }
            var patterns: [String] = []
            var rest = line[line.startIndex..<ret.lowerBound]
            while let open = rest.range(of: "/^"), let shut = rest.range(of: "$/.test(model)", range: open.upperBound..<rest.endIndex) {
                patterns.append("^" + rest[open.upperBound..<shut.lowerBound] + "$")
                rest = rest[shut.upperBound...]
            }
            rules.append((patterns, efforts))
        }
        return rules
    }

    static func settingsEfforts(_ model: String, rules: [(patterns: [String], efforts: [String])]) -> [String]? {
        for rule in rules {
            if rule.patterns.isEmpty { return rule.efforts }
            for pattern in rule.patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
                if regex.firstMatch(in: model, range: NSRange(model.startIndex..., in: model)) != nil { return rule.efforts }
            }
        }
        return nil
    }

    static func subscriptionPickerOptions(in html: String) -> [String] {
        guard let start = html.range(of: "id=\"subscription-model-choice\""),
              let end = html.range(of: "</select>", range: start.upperBound..<html.endIndex) else { return [] }
        let block = String(html[start.upperBound..<end.lowerBound])
        guard let regex = try? NSRegularExpression(pattern: #"<option value="([^"]*)""#) else { return [] }
        return regex.matches(in: block, range: NSRange(block.startIndex..., in: block)).compactMap {
            Range($0.range(at: 1), in: block).map { String(block[$0]) }
        }
    }
}
