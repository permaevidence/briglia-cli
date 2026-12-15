import Foundation

/// The OpenRouter model picker's presets (owner request 2026-10-18), in the
/// owner's order. A preset with `autoHost` gets that host pinned
/// automatically the first time it is picked without a host decision for
/// that model (plan §4 row 1); a user's own choice always wins.
enum OpenRouterPresets {
    struct Preset: Equatable {
        /// Telegram callback key (`bm1:r:<key>`), immutable.
        let key: String
        let id: String
        let label: String
        let autoHost: String?
        let autoHostName: String?
    }

    /// Owner decision 2026-12-14 (Telegram 9879, replacing 9852's Cloudflare).
    /// Together does not host 1214. Fireworks is listed at the same price
    /// and on OpenRouter's ZDR list; with Fireworks pinned that day, two
    /// parallel tool calls worked, reasoning replay passed with and without
    /// reasoning_content, 3 of 3 repeated ~5k-token prefixes hit the prompt
    /// cache, and image input worked.
    private static let dsflash1214 = Preset(key: "dsflash1214", id: "deepseek/deepseek-v4.1-flash-1214",
        label: "DeepSeek V4.1 Flash 1214", autoHost: "fireworks", autoHostName: "Fireworks")

    /// The 1017 snapshot auto-pins Together like the old default: on
    /// 2026-10-30 OpenRouter's public endpoint list showed Together serving
    /// it with tools, and a 2026-10-25 probe got 8/8 complete multi-tool
    /// calls there (inference-net dropped tool-call fields).
    static let dsflash1017 = Preset(key: "dsflash1017", id: "deepseek/deepseek-v4.1-flash-1017",
        label: "DeepSeek V4.1 Flash 1017", autoHost: "together", autoHostName: "Together")

    /// New setup uses the first entry and its suggested host.
    static let picker: [Preset] = [dsflash1214, dsflash1017]

    /// Keep every shipped key bound to its original ID, including "default"
    /// for the undated Flash. Old buttons, typed IDs and saved pins use this list.
    static let known: [Preset] = [
        dsflash1214, dsflash1017,
        Preset(key: "default", id: "deepseek/deepseek-v4.1-flash", label: "DeepSeek V4.1 Flash",
               autoHost: "together", autoHostName: "Together"),
        Preset(key: "haiku55", id: "anthropic/claude-haiku-5.5", label: "Claude Haiku 5.5",
               autoHost: "google-vertex", autoHostName: "Google Vertex"),
        Preset(key: "luna", id: "openai/gpt-6-luna", label: "GPT-6 Luna",
               autoHost: "openai", autoHostName: "OpenAI"),
        // 0.2.71 (owner, 2026-11-17, the day OpenAI released them). Probed
        // live that day on OpenRouter's chat route with the OpenAI host
        // pinned as Briglia pins it (`only: ["openai"]`, no fallbacks) and
        // unpinned: text, tools, the JSON patch tool, images, reasoning
        // replay, effort minimal…max (`none` is refused by OpenRouter:
        // "Reasoning is mandatory for this endpoint"). OpenRouter also lists
        // Azure and Amazon Bedrock hosts for both; not probed.
        Preset(key: "sol62", id: "openai/gpt-6.2-sol", label: "GPT-6.2 Sol",
               autoHost: "openai", autoHostName: "OpenAI"),
        Preset(key: "astra62", id: "openai/gpt-6.2-astra", label: "GPT-6.2 Astra",
               autoHost: "openai", autoHostName: "OpenAI"),
        // 0.2.80 (owner, 2026-12-12). OpenRouter's public endpoint lists that
        // day show an `openai` endpoint with tools and reasoning for both
        // (and Bedrock for Astra; Vertex and Azure for Terra), at OpenAI's
        // own rates. Pinned like GPT-6.2; not probed with a key.
        Preset(key: "astra63", id: "openai/gpt-6.3-astra", label: "GPT-6.3 Astra",
               autoHost: "openai", autoHostName: "OpenAI"),
        Preset(key: "terra61", id: "openai/gpt-6.1-terra", label: "GPT-6.1 Terra",
               autoHost: "openai", autoHostName: "OpenAI"),
        Preset(key: "glm53flash", id: "z-ai/glm-5.3-flash", label: "GLM 5.3 Flash",
               autoHost: "together", autoHostName: "Together"),
    ]

    static let typedModelHelp = "Briglia also recognizes older presets by ID and uses their image and host settings. Other IDs get no automatic host pin."

    static func choices(saved: String?) -> [Preset] {
        guard let saved, let preset = preset(forModel: saved), !picker.contains(preset) else { return picker }
        return picker + [preset]
    }

    static func preset(forKey key: String) -> Preset? { known.first { $0.key == key } }
    static func preset(forModel id: String) -> Preset? { known.first { $0.id == id } }
    static func isCatalogModel(_ id: String) -> Bool { preset(forModel: id) != nil }

    /// Display name of a host slug (preset hosts by name, others verbatim).
    static func hostName(_ slug: String) -> String {
        known.first { $0.autoHost == slug }?.autoHostName ?? slug
    }

    /// Host status of one model for the picker, decided from one store
    /// snapshot (plan §7 / §13.4 / §13.6).
    enum HostState: String {
        case autoWillPin = "auto_will_pin"
        case autoPinned = "auto_pinned"
        case autoUnavailable = "auto_unavailable"
        case upgradePending = "upgrade_pending"
        case userHost = "user_host"
        case userAutomatic = "user_automatic"
        case released
        case corrupt
        case unsupported
        case pendingLegacy = "pending_legacy"
        case none
    }

    struct HostStatus: Equatable {
        let state: HostState
        /// Host slugs involved (pinned, or released `was`), possibly empty.
        let hosts: [String]
    }

    static func hostStatus(model: String, store: [String: String], autoFailed: Bool = false) -> HostStatus {
        let preset = preset(forModel: model)
        if let pending = OpenRouterPinMap.pendingLegacy(store), pending.model == model {
            return HostStatus(state: .pendingLegacy, hosts: OpenRouterPinMap.legacySlugs(store))
        }
        let legacy = OpenRouterPinMap.legacySlugs(store)
        if !legacy.isEmpty, OpenRouterPinMap.effectiveORModel(store) == model {
            return HostStatus(state: .userHost, hosts: legacy)
        }
        switch OpenRouterPinMap.state(store) {
        case .corrupt: return HostStatus(state: .corrupt, hosts: [])
        case .unsupported: return HostStatus(state: .unsupported, hosts: [])
        case .absent:
            let inUse = OpenRouterPinMap.effectiveORModel(store) == model && !OpenRouterPinMap.broken(35)
            return HostStatus(state: preset?.autoHost == nil ? .none : inUse ? .autoUnavailable : .autoWillPin,
                              hosts: preset?.autoHost.map { [$0] } ?? [])
        case .valid(let map):
            if let entry = map.models[model] {
                switch entry.by {
                case .preset: return HostStatus(state: .autoPinned, hosts: entry.hosts)
                case .released: return HostStatus(state: .released, hosts: entry.was ?? [])
                case .user, .migrated:
                    return HostStatus(state: entry.hosts.isEmpty ? .userAutomatic : .userHost, hosts: entry.hosts)
                }
            }
            if map.upgrade?.model == model, let host = preset?.autoHost {
                return HostStatus(state: .upgradePending, hosts: [host])
            }
            if let host = preset?.autoHost {
                // The model IN USE with no entry and no pending operation:
                // either its auto-pin was attempted on the switch and didn't
                // land (failed or unchecked listing), or it was already in
                // use before its preset gained a host (e.g. 1017 on an
                // upgraded install, outside the frozen D10 list). No host is
                // chosen; /orprovider default pins the preset host.
                // Other models: it will be pinned when picked.
                let inUse = OpenRouterPinMap.effectiveORModel(store) == model && !OpenRouterPinMap.broken(35)
                return HostStatus(state: autoFailed || inUse ? .autoUnavailable : .autoWillPin, hosts: [host])
            }
            return HostStatus(state: .none, hosts: [])
        }
    }

    /// One English clause for Telegram/terminal (D4: new text English-only).
    static func hostClause(_ status: HostStatus) -> String {
        let names = status.hosts.map(hostName).joined(separator: ", ")
        switch status.state {
        case .autoWillPin: return "Host: \(names), pinned automatically when picked"
        case .autoPinned: return "Host: \(names) (pinned automatically)"
        case .autoUnavailable: return "Host: chosen by OpenRouter (no host chosen; /orprovider default pins Briglia's suggested host, \(names))"
        case .upgradePending: return "Host: \(names) will be applied when OpenRouter confirms it"
        case .userHost: return "Host: \(names) (your choice)"
        case .userAutomatic: return "Host: chosen by OpenRouter (your choice)"
        case .released: return "Host: chosen by OpenRouter (\(names) stopped serving this model)"
        case .corrupt, .unsupported: return "Host: saved hosts unreadable (routing automatic until you choose a host)"
        case .pendingLegacy: return "Host: old pin \(names) still in use (choose a host with /orprovider before switching model)"
        case .none: return "Host: chosen by OpenRouter (nothing pinned automatically)"
        }
    }
}
