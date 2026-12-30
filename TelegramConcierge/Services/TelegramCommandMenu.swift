import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Inline-keyboard menus for `/provider`, `/model` and `/effort` on Telegram
/// (owner request 2026-09-07). Pure: builds each menu's text and button rows
/// and encodes/decodes the button payload. ConversationManager turns a
/// decoded tap into the exact typed command ("/effort high") and runs the
/// ordinary handler, so a tap can never do anything typing couldn't — the
/// idle guard, validation and profile receipts stay in one place.
///
/// Provider buttons cover configured profiles. OpenCode Go, ChatGPT and
/// OpenRouter offer model buttons plus an option to type a model ID.
/// Non-Telegram channels always receive the plain text.
///
/// Context binding (Codex R1, 2026-09-07): a keyboard outlives the state it
/// was built for — the user can hop providers and tap an old menu later. So
/// a model button carries the profile it was built for and an effort button
/// an opaque profile+model context; ConversationManager refuses a tap whose
/// context no longer matches the active state instead of applying it to
/// whatever is active now. Provider buttons name their destination and need
/// no binding.
enum TelegramCommandMenu {
    struct Button: Equatable {
        let label: String
        /// callback_data — see `encode`.
        let data: String
    }

    struct Menu: Equatable {
        let text: String
        /// Empty when the menu has no buttons (send as plain text).
        let rows: [[Button]]
    }

    enum Action: Equatable {
        case provider(String)
        /// `profile`: the provider profile the menu was built for.
        case model(profile: String, id: String)
        /// "Type a model name…" — informational, no state change.
        case modelTyped
        /// `context`: `effortContext(profile:model:)` at menu time.
        case effort(context: String, level: String)
        /// `/orprovider` (0.2.30): `slug` is an OpenRouter base provider slug
        /// or "off"; `context` binds the menu to the OpenRouter model it
        /// listed hosts for (same hash as effort).
        case orProvider(context: String, slug: String)
        /// OpenRouter picker preset (v0.2.56): an allowlisted catalog key,
        /// because OpenRouter ids contain "/" (refused by the `m` charset).
        case openRouterPreset(key: String)
        /// "Show more" under a cut answer; `left` is how many characters
        /// its notice says are left, which names the answer.
        case more(left: Int)
    }

    /// A cut answer as Telegram shows it: the same visible text to the same
    /// last character, a line about the rest, and a button in place of
    /// "Send /continue". Everything else goes out as it is.
    static func continuation(for text: String) -> (text: String, keyboard: TelegramInlineKeyboardMarkup)? {
        guard let cut = ConversationManager.cutAnswer(text), let data = encode(.more(left: cut.left)) else { return nil }
        let about = max(100, (cut.left + 50) / 100 * 100)
        return (cut.visible + "…\n\nAbout \(about) more characters. Skip it if you don't need it: long texts dilute memory." + cut.after,
                TelegramInlineKeyboardMarkup(inlineKeyboard: [[TelegramInlineKeyboardButton(text: "Show more", callbackData: data)]]))
    }

    /// Versioned prefix: a keyboard left over from an older build decodes as
    /// unknown rather than as some other command.
    static let dataPrefix = "bm1"
    /// Telegram's hard cap on callback_data.
    static let maxDataBytes = 64
    static let typedModelMarker = "?"
    static let maxArgumentLength = 48
    private static let argumentScalars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789._-")

    /// Arguments are restricted to the id charset used by profiles, model ids
    /// and effort levels — nothing a tap decodes to can carry whitespace or a
    /// second command.
    static func isValidArgument(_ value: String) -> Bool {
        !value.isEmpty && value.count <= maxArgumentLength
            && value.unicodeScalars.allSatisfy { argumentScalars.contains($0) }
    }

    /// Opaque, compact binding of an effort menu to the state it was built
    /// for: 8 hex chars of SHA-256(profile ⊕ model). Any model id fits (custom
    /// endpoints use slashes and capitals that the argument charset refuses),
    /// and the payload stays well under 64 bytes.
    static func effortContext(profile: String, model: String) -> String {
        let digest = SHA256.hash(data: Data("\(profile)\u{0}\(model)".utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    static func isValidContext(_ value: String) -> Bool {
        value.count == 8 && value.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// Payloads: `bm1:p:<profile>`, `bm1:m:<profile>:<model-id>`, `bm1:m:?`,
    /// `bm1:e:<context>:<level>`, `bm1:o:<context>:<slug>`. nil when a field
    /// can't be carried (charset or the 64-byte cap) — a variant tag with a
    /// slash (`deepinfra/turbo`) is typed-only.
    static func encode(_ action: Action) -> String? {
        let data: String
        switch action {
        case .provider(let value):
            guard isValidArgument(value) else { return nil }
            data = "\(dataPrefix):p:\(value)"
        case .model(let profile, let id):
            guard isValidArgument(profile), isValidArgument(id) else { return nil }
            data = "\(dataPrefix):m:\(profile):\(id)"
        case .modelTyped:
            data = "\(dataPrefix):m:\(typedModelMarker)"
        case .effort(let context, let level):
            guard isValidContext(context), isValidArgument(level) else { return nil }
            data = "\(dataPrefix):e:\(context):\(level)"
        case .orProvider(let context, let slug):
            guard isValidContext(context), isValidArgument(slug) else { return nil }
            data = "\(dataPrefix):o:\(context):\(slug)"
        case .openRouterPreset(let key):
            guard OpenRouterPresets.preset(forKey: key) != nil, isValidArgument(key) else { return nil }
            data = "\(dataPrefix):r:\(key)"
        case .more(let left):
            guard ConversationManager.continuationCount(String(left)) != nil else { return nil }
            data = "\(dataPrefix):c:\(left)"
        }
        guard data.utf8.count <= maxDataBytes else { return nil }
        return data
    }

    static func decode(_ data: String) -> Action? {
        guard data.utf8.count <= maxDataBytes else { return nil }
        let parts = data.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts[0] == dataPrefix else { return nil }
        switch (parts[1], parts.count) {
        case ("p", 3):
            return isValidArgument(parts[2]) ? .provider(parts[2]) : nil
        case ("m", 3):
            return parts[2] == typedModelMarker ? .modelTyped : nil
        case ("m", 4):
            return isValidArgument(parts[2]) && isValidArgument(parts[3]) ? .model(profile: parts[2], id: parts[3]) : nil
        case ("e", 4):
            return isValidContext(parts[2]) && isValidArgument(parts[3]) ? .effort(context: parts[2], level: parts[3]) : nil
        case ("o", 4):
            return isValidContext(parts[2]) && isValidArgument(parts[3]) ? .orProvider(context: parts[2], slug: parts[3]) : nil
        case ("r", 3):
            // Exactly three components and an allowlisted key.
            return OpenRouterPresets.preset(forKey: parts[2]) != nil ? .openRouterPreset(key: parts[2]) : nil
        case ("c", 3):
            return ConversationManager.continuationCount(parts[2]).map { .more(left: $0) }
        default:
            return nil
        }
    }

    /// The typed command a tap stands for; nil for the informational button.
    static func commandText(for action: Action) -> String? {
        switch action {
        case .provider(let value): return "/provider \(value)"
        case .model(_, let id): return "/model \(id)"
        case .modelTyped: return nil
        case .effort(_, let level): return "/effort \(level)"
        case .orProvider(_, let slug): return "/orprovider \(slug)"
        case .openRouterPreset(let key): return OpenRouterPresets.preset(forKey: key).map { "/model \($0.id)" }
        case .more(let left): return "/continue \(left)"
        }
    }

    // MARK: - /provider

    struct ProviderChoice: Equatable {
        let id: String
        let displayName: String
        let active: Bool
    }

    /// `statusLines` is the same listing the typed command prints; the
    /// buttons cover the CONFIGURED profiles only (two per row).
    static func providerMenu(statusLines: [String], configured: [ProviderChoice]) -> Menu {
        var lines = ["Providers — tap one to switch, or /provider <name>:"]
        lines.append(contentsOf: statusLines)
        lines.append("Add or edit providers with `briglia menu` or `briglia setup` in a terminal.")
        let buttons = configured.compactMap { choice -> Button? in
            guard let data = encode(.provider(choice.id)) else { return nil }
            return Button(label: (choice.active ? "✓ " : "") + choice.displayName, data: data)
        }
        return Menu(text: lines.joined(separator: "\n"), rows: chunk(buttons, perRow: 2))
    }

    // MARK: - /model

    struct ModelChoice: Equatable {
        let id: String
        let label: String
        let textOnly: Bool
    }

    enum ModelCatalog: Equatable {
        case opencode([ModelChoice])
        case chatgpt
        /// OpenRouter presets with their host clause (EN).
        case openrouter([OpenRouterRow])
    }

    struct OpenRouterRow: Equatable {
        let key: String
        let id: String
        let label: String
        let hostClause: String
    }

    static var chatGPTChoices: [ModelChoice] {
        ResponsesAdapter.subscriptionModelChoices.map { ModelChoice(id: $0.id, label: $0.label, textOnly: false) }
    }

    /// One button per catalog entry (the active one ticked, text-only ones
    /// tagged) plus the "type a model name" button; the text keeps the
    /// typed-command hint so nothing is lost for users who prefer typing.
    /// `profile` is the provider the menu is built for — bound into every
    /// model button.
    static func modelMenu(catalog: ModelCatalog, profile: String, current: String) -> Menu {
        let choices: [ModelChoice]
        let heading: String
        switch catalog {
        case .opencode(let list): choices = list; heading = "OpenCode Go catalog — tap a model:"
        case .chatgpt: choices = chatGPTChoices; heading = "ChatGPT subscription models — tap a model:"
        case .openrouter(let rows): return openRouterModelMenu(rows: rows, current: current)
        }
        var lines = ["Current model: \(current.isEmpty ? "(not set)" : current)", heading]
        var rows: [[Button]] = []
        for choice in choices {
            guard let data = encode(.model(profile: profile, id: choice.id)) else { continue }
            var label = (choice.id == current ? "✓ " : "") + choice.label
            if choice.textOnly { label += " · text-only" }
            rows.append([Button(label: label, data: data)])
        }
        if let typed = encode(.modelTyped) {
            rows.append([Button(label: "Type a model name…", data: typed)])
        }
        lines.append("Or /model <model-id> — takes effect from the next message.")
        return Menu(text: lines.joined(separator: "\n"), rows: rows)
    }

    /// OpenRouter picker: one row per preset (label + whether/which host is
    /// pinned automatically) plus "Other model…".
    static func openRouterModelMenu(rows: [OpenRouterRow], current: String) -> Menu {
        var lines = ["Current model: \(current.isEmpty ? "(not set)" : current)",
                     "OpenRouter — tap a model (each remembers its own host):"]
        var buttons: [[Button]] = []
        for (index, row) in rows.enumerated() {
            lines.append("• \(row.label)\(index == 0 ? " · default" : "") — \(row.id)\n  \(row.hostClause)")
            guard let data = encode(.openRouterPreset(key: row.key)) else { continue }
            let short = row.hostClause.replacingOccurrences(of: "Host: ", with: "")
            buttons.append([Button(label: (row.id == current ? "✓ " : "") + row.label + (index == 0 ? " · default" : "") + " — " + short, data: data)])
        }
        if let typed = encode(.modelTyped) {
            buttons.append([Button(label: "Other model… (type /model vendor/model-id)", data: typed)])
        }
        lines.append("Or /model <vendor/model-id> for any OpenRouter model. \(OpenRouterPresets.typedModelHelp) Takes effect from the next message.")
        return Menu(text: lines.joined(separator: "\n"), rows: buttons)
    }

    // MARK: - /effort

    /// `levels` in the order the provider accepts them; `offAllowed` adds the
    /// "endpoint default" button (`/effort off`); `context` is
    /// `effortContext(profile:model:)` for the state the menu is built for.
    static func effortMenu(levels: [String], context: String, current: String, currentDescription: String, offAllowed: Bool) -> Menu {
        var lines = ["Current reasoning effort: \(currentDescription)", "Tap a level, or /effort <level>:"]
        var rows = chunk(levels.compactMap { level -> Button? in
            guard let data = encode(.effort(context: context, level: level)) else { return nil }
            return Button(label: (level == current ? "✓ " : "") + level, data: data)
        }, perRow: 3)
        if offAllowed, let data = encode(.effort(context: context, level: "off")) {
            rows.append([Button(label: (current.isEmpty ? "✓ " : "") + "Endpoint default (off)", data: data)])
            lines.append("\"Endpoint default\" sends no effort field (/effort off).")
        }
        lines.append("Takes effect from the next message.")
        return Menu(text: lines.joined(separator: "\n"), rows: rows)
    }

    // MARK: - /orprovider

    /// One row per host OpenRouter serves `model` from (base slugs, in
    /// OpenRouter's order) plus "Automatic"; `context` =
    /// `effortContext(profile: "openrouter", model:)` so a tap after a
    /// model switch is refused as stale instead of pinning a host that may
    /// not serve the new model.
    static func orProviderMenu(model: String, choices: [OpenRouterProviderPin.Endpoint], context: String, pinned: [String]) -> Menu {
        var lines = [
            "Current OpenRouter host pin: \(pinned.isEmpty ? "automatic routing" : pinned.joined(separator: ", "))",
            "Hosts serving \(model) — tap one to pin it (requests then fail instead of hopping when it is unavailable):",
        ]
        var rows: [[Button]] = []
        for endpoint in choices {
            guard let data = encode(.orProvider(context: context, slug: endpoint.baseSlug)) else { continue }
            let isPinned = pinned.contains { OpenRouterProviderPin.matches(pin: $0, endpoint: endpoint) }
            rows.append([Button(label: (isPinned ? "✓ " : "") + OpenRouterProviderPin.describe(endpoint), data: data)])
        }
        if let data = encode(.orProvider(context: context, slug: "off")) {
            rows.append([Button(label: (pinned.isEmpty ? "✓ " : "") + "Automatic (OpenRouter routing)", data: data)])
        }
        lines.append("Or /orprovider <slug> (a full tag like deepinfra/turbo targets one variant); /orprovider off releases the pin. Takes effect from the next message.")
        return Menu(text: lines.joined(separator: "\n"), rows: rows)
    }

    // MARK: - Helpers

    static func chunk(_ buttons: [Button], perRow: Int) -> [[Button]] {
        guard perRow > 0, !buttons.isEmpty else { return [] }
        return stride(from: 0, to: buttons.count, by: perRow).map { Array(buttons[$0..<min($0 + perRow, buttons.count)]) }
    }

    /// Wire form of a menu's rows.
    static func keyboard(for menu: Menu) -> TelegramInlineKeyboardMarkup? {
        guard !menu.rows.isEmpty else { return nil }
        return TelegramInlineKeyboardMarkup(inlineKeyboard: menu.rows.map { row in
            row.map { TelegramInlineKeyboardButton(text: $0.label, callbackData: $0.data) }
        })
    }

    /// Text a frozen menu shows after a tap: the original menu plus the
    /// choice, keyboard gone.
    static func frozenText(original: String, note: String) -> String {
        original.isEmpty ? note : "\(original)\n\n\(note)"
    }
}
