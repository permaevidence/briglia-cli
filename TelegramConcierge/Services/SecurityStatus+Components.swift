import Foundation

/// Briglia's own dependencies as installed on this machine, classified
/// against what this build pins (full inventory: security/dependencies.json
/// in the repository). Pure classifiers + one live collector; read-only.
extension SecurityStatus {

    // MARK: - Classifiers (pure; exercised by the selftest)

    static func classifyPlaywright(_ shape: ManagedPlaywright.EntryShape, bundledHash: String?) -> Component {
        switch shape {
        case .managed(let token):
            let hash = ManagedPlaywright.Layout.lockfileHash(ofToken: token)
            if let bundledHash, bundledHash != hash {
                return Component(name: "Playwright MCP", state: .differs,
                                 detail: "installed lockfile \(hash) differs from this build's \(bundledHash) (switched at the next successful start)")
            }
            return Component(name: "Playwright MCP", state: .pinned, detail: "lockfile \(hash), sha512 per package, installed without scripts")
        case .legacyAuto:
            return Component(name: "Playwright MCP", state: .unpinned, detail: "legacy `npx @playwright/mcp@latest` entry (replaced by the pinned install at the next successful start)")
        case .userAuthored, .managedEdited:
            return Component(name: "Playwright MCP", state: .userOwned, detail: "your own mcp.json entry — not managed by Briglia")
        case .absent, .disabled:
            return Component(name: "Playwright MCP", state: .notInstalled, detail: shape == .disabled ? "disabled in mcp.json" : "not registered")
        }
    }


    /// `resolved` is `path` with symlinks resolved; `managedRoot` is the
    /// directory Briglia's Node installer extracts to.
    static func classifyNode(path: String?, resolved: String?, managedRoot: String, version: String?) -> Component {
        guard let path else {
            return Component(name: "Node.js", state: .notInstalled, detail: "not found")
        }
        let v = version.map { " \($0)" } ?? ""
        let target = resolved ?? path
        if target == managedRoot || target.hasPrefix(managedRoot.hasSuffix("/") ? managedRoot : managedRoot + "/") {
            return Component(name: "Node.js", state: .unpinned,
                             detail: "legacy copy\(v) in ~/.local/node from an older Briglia (latest LTS at install time, never updated); Briglia selects its own Node at the next start")
        }
        return Component(name: "Node.js", state: .userOwned, detail: "\(path)\(v); Briglia only needs ≥ \(ManagedPlaywright.minimumNodeMajor) and never replaces it")
    }

    /// This binary's own release identity and the anti-rollback floor an
    /// earlier update check recorded for this channel.
    struct BinaryInfo: Equatable {
        var version: String
        var sequence: Int
        /// Highest verified release sequence on this channel (nil: no check
        /// has recorded one yet).
        var floor: Int?
        /// The trust file exists but cannot be parsed.
        var trustUnreadable: Bool
    }

    /// The persisted floor for `domain`, parsed exactly like
    /// `ReleaseTrustStore` does, but from bytes already read: no lock file,
    /// no directory is created (a lockless read is consistent because every
    /// store is a whole-file rename).
    static func parseTrust(_ data: Data?, domain: String) -> (floor: Int?, unreadable: Bool) {
        guard let data else { return (nil, false) }
        guard let state = try? JSONDecoder().decode(ReleaseTrustStore.State.self, from: data),
              state.schema == ReleaseTrustStore.schemaVersion,
              state.domains.values.allSatisfy({ $0 >= 1 }) else { return (nil, true) }
        return (state.domains[domain], false)
    }

    /// Absent (nothing at the path) = nothing recorded yet. Anything there
    /// that cannot be read as a file (a directory, a denied read) is
    /// unreadable, never "none recorded".
    static func readTrust(path: String, domain: String) -> (floor: Int?, unreadable: Bool) {
        var st = stat()
        guard lstat(path, &st) == 0 || errno != ENOENT else { return (nil, false) }
        return parseTrust(FileManager.default.contents(atPath: path) ?? Data(), domain: domain)
    }

    static func liveBinaryInfo() -> BinaryInfo {
        let trust = readTrust(path: ReleaseTrustStore.fileURL.path, domain: ReleasePolicy.effective.trustDomain)
        return BinaryInfo(version: adaCLIVersion, sequence: adaCLIReleaseSequence,
                          floor: trust.floor, trustUnreadable: trust.unreadable)
    }

    static func classifyToolchain(manifest: [String: String]) -> Component? {
        guard !manifest.isEmpty else { return nil }
        return Component(name: "userdata toolchain", state: .osRepo,
                         detail: "\(manifest.count) packages from this device's apt sources; updated only by `briglia toolchain upgrade`")
    }

    // MARK: - Live collector

    /// `probeVersions: false` avoids every child process (for /status).
    static func components(probeVersions: Bool) -> [Component] {
        var out: [Component] = []
        let layout = ManagedPlaywright.Layout()
        let entry = MCPRegistry.loadConfigsFromDisk().first { $0.name == ManagedPlaywright.serverName }
        out.append(classifyPlaywright(ManagedPlaywright.shape(of: entry, layout: layout),
                                      bundledHash: (try? ManagedPlaywright.Manifests.bundled())?.lockfileHash))
        // Briglia's private runtimes (security plan v24 §7.9.6): AgentMail,
        // the Node it selected, the Python venv — from their receipts.
        let runtimes = RuntimeStatus.all()
        out += runtimes
        if !runtimes.contains(where: { $0.name == "Node.js" }) {
            let node = NodeInstaller.detectNode()
            var version: String? = nil
            if probeVersions, let node {
                let r = UserdataToolchain.run(node, ["--version"], timeout: 10)
                let text = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
                if r.exitCode == 0, text.hasPrefix("v"), text.count < 32 { version = text }
            }
            out.append(classifyNode(path: node, resolved: node.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                                    managedRoot: NodeInstaller.installRoot.resolvingSymlinksInPath().path, version: version))
        }
        if let tc = classifyToolchain(manifest: UserdataToolchain.loadManifest()) { out.append(tc) }
        return out
    }

    // MARK: - Rendering

    static func age(_ date: Date?, now: Date) -> String {
        guard let date else { return "age unknown" }
        let s = max(0, Int(now.timeIntervalSince(date)))
        if s < 3600 { return "\(max(1, s / 60)) min ago" }
        if s < 2 * 86_400 { return "\(s / 3600) h ago" }
        return "\(s / 86_400) days ago"
    }

    static func describe(_ u: Updates, now: Date) -> String {
        switch u {
        case .none(let source, let asOf):
            return "\(source): no pending updates (as of \(age(asOf, now: now)))"
        case .pending(let source, let total, let security, let asOf):
            let sec = security.map { ", \($0) security" } ?? ""
            return "\(source): \(total) update\(total == 1 ? "" : "s") pending\(sec) (as of \(age(asOf, now: now)))"
        case .unknown(let source, let reason):
            return "\(source): unknown — \(reason)"
        }
    }

    /// One reason the line needs attention, in both page languages.
    struct Reason: Equatable {
        let en: String
        let it: String
    }

    /// Needs attention: a newer signed release already seen, an unreadable
    /// trust record, a Briglia copy behind its pin, pending OS security
    /// updates, a needed restart, stale or unknown OS data. Never "up to
    /// date": this status has no advisory data.
    static func attentionReasons(_ components: [Component], _ host: HostReport?, binary: BinaryInfo? = nil,
                                 update: UpdateNoticeText.Status? = nil, tools: LocalToolsText.Status? = nil) -> [Reason] {
        var reasons: [Reason] = (update?.reasons ?? []) + (tools?.reasons ?? [])
        if let binary {
            if let floor = binary.floor, floor > binary.sequence {
                reasons.append(Reason(en: "a newer signed Briglia release was seen (sequence \(floor)) — send /upgrade",
                                      it: "è uscita una versione firmata più recente di Briglia (sequenza \(floor)): invia /upgrade"))
            }
            if binary.trustUnreadable {
                reasons.append(Reason(en: "the release-trust record is unreadable",
                                      it: "il registro anti-rollback non è leggibile"))
            }
        }
        let behind = components.filter { $0.state == .differs }.map(\.name)
        if !behind.isEmpty {
            let names = behind.joined(separator: ", ")
            reasons.append(Reason(en: "differs from this build's pin: \(names)", it: "diversa dalla versione prevista: \(names)"))
        }
        for c in components where [.off, .unknownState, .restartPending].contains(c.state) {
            switch c.state {
            case .off: reasons.append(Reason(en: "\(c.name) is off: \(c.detail)", it: "\(c.name) è disattivato: \(c.detail)"))
            case .unknownState: reasons.append(Reason(en: "\(c.name) does not match its install receipt", it: "\(c.name) non corrisponde alla sua ricevuta di installazione"))
            default: reasons.append(Reason(en: "\(c.name): restart pending (send /restart)", it: "\(c.name): serve un riavvio (invia /restart)"))
            }
        }
        guard let host else { return reasons }
        for u in host.updates {
            if case .pending(let source, _, let security, _) = u, (security ?? 1) > 0 {
                reasons.append(security == nil
                    ? Reason(en: "\(source) updates pending", it: "aggiornamenti \(source) in attesa")
                    : Reason(en: "\(source) security updates pending", it: "aggiornamenti di sicurezza \(source) in attesa"))
            }
            if case .unknown(let source, _) = u {
                reasons.append(Reason(en: "\(source) status unknown", it: "stato \(source) sconosciuto"))
            }
        }
        if host.stale {
            let names = host.staleSources.isEmpty ? "" : " (\(host.staleSources.joined(separator: ", ")))"
            reasons.append(Reason(en: "update information more than 7 days old\(names)",
                                  it: "informazioni sugli aggiornamenti più vecchie di 7 giorni\(names)"))
        }
        if host.rebootRequired {
            reasons.append(Reason(en: "restart required by OS updates", it: "riavvio richiesto dagli aggiornamenti del sistema"))
        }
        return reasons
    }

    static func needsAttention(_ components: [Component], _ host: HostReport?, binary: BinaryInfo? = nil,
                               update: UpdateNoticeText.Status? = nil, tools: LocalToolsText.Status? = nil) -> [String] {
        attentionReasons(components, host, binary: binary, update: update, tools: tools).map(\.en)
    }

    /// One line for /status and doctor's header. `hosted`: a Briglia that
    /// the Briglia app runs (host contract) names no terminal command.
    static func summaryLine(components: [Component], host: HostReport?, now: Date, binary: BinaryInfo? = nil,
                            update: UpdateNoticeText.Status? = nil, tools: LocalToolsText.Status? = nil,
                            hosted: Bool = HostContext.isHosted) -> String {
        let unpinned = components.filter { $0.state == .unpinned }.map(\.name)
        let pinned = components.filter { $0.state == .pinned }.count
        var parts: [String] = []
        if let binary { parts.append("Briglia \(binary.version) (release \(binary.sequence))") }
        if let update {
            parts.append(update.part)
            if let notice = update.lastNotice { parts.append(notice) }
        }
        parts.append("\(pinned) pinned" + (unpinned.isEmpty ? "" : ", unpinned: \(unpinned.joined(separator: ", "))"))
        if let tools { parts.append(tools.part) }
        if let host {
            parts += host.updates.map { describe($0, now: now) }
        } else {
            parts.append(hosted ? "OS updates: checking… (ask again in a moment)"
                                : "OS updates: checking… (ask again in a moment, or run `briglia doctor`)")
        }
        let reasons = needsAttention(components, host, binary: binary, update: update, tools: tools)
        let head = reasons.isEmpty ? "🛡️ Security" : "🛡️ Security — needs attention (\(reasons.joined(separator: "; ")))"
        return head + ": " + parts.joined(separator: " · ")
    }

    static func binaryLine(_ b: BinaryInfo, checkRecorded: Bool = false) -> String {
        let floor: String
        if b.trustUnreadable {
            floor = "unreadable (the next update check rebuilds it from this binary's sequence)"
        } else if let f = b.floor {
            floor = f > b.sequence ? "\(f) — a newer signed release was already seen; `briglia upgrade` installs it" : "\(f)"
        } else {
            floor = "none recorded yet (no update check on this channel)"
        }
        return "Briglia \(b.version): signed release sequence \(b.sequence); anti-rollback floor on this channel: \(floor)"
            + (checkRecorded ? "" : "; the time of the last update check is not recorded")
    }

    static func doctorLines(components: [Component], host: HostReport, now: Date, binary: BinaryInfo? = nil,
                            update: UpdateNoticeText.Status? = nil, tools: LocalToolsText.Status? = nil) -> [String] {
        var lines = [summaryLine(components: components, host: host, now: now, binary: binary, update: update, tools: tools)]
        if let binary { lines.append(binaryLine(binary, checkRecorded: update != nil)) }
        if let update { lines += update.details }
        if let tools { lines += tools.details }
        for c in components { lines.append("\(c.name): \(c.state.label) — \(c.detail)") }
        for u in host.updates { lines.append(describe(u, now: now)) }
        if host.stale { lines.append("update information more than 7 days old\(host.staleSources.isEmpty ? "" : " (" + host.staleSources.joined(separator: ", ") + ")"): the counts above may be out of date") }
        if host.rebootRequired { lines.append("the OS reports that a restart is required to finish installed updates") }
        lines.append("read-only: nothing was installed or changed; no advisory data here — the repository's daily watch tracks advisories")
        if tools != nil { lines.append("tool advisories come from Briglia's signed daily list, matched on this machine; the best result is \"no known issues\", never \"safe\"") }
        return lines
    }

    /// The menu dashboard's Security note (both languages; the page picks).
    /// `checking` while the first host check is still running.
    static func menuPayload(components: [Component], host: HostReport?, binary: BinaryInfo?,
                            update: UpdateNoticeText.Status? = nil, updateCheckOn: Bool? = nil,
                            tools: LocalToolsText.Status? = nil) -> [String: Any] {
        let reasons = attentionReasons(components, host, binary: binary, update: update, tools: tools)
        var out: [String: Any] = ["checking": host == nil, "attention": reasons.map(\.en), "attention_it": reasons.map(\.it)]
        if let updateCheckOn { out["update_check"] = updateCheckOn }
        return out
    }
}

/// /status cache: the host check runs at most once per `ttl`, off the
/// caller's thread; /status itself never waits for a child process.
final class SecurityStatusCache: @unchecked Sendable {
    static let shared = SecurityStatusCache()
    static let ttl: TimeInterval = 6 * 3600

    private let lock = NSLock()
    private var host: (at: Date, report: SecurityStatus.HostReport)?
    private var running = false

    /// The cached host report, starting a background refresh when absent or
    /// older than `ttl`.
    func hostReport(now: Date = Date(), probe: @escaping () -> SecurityStatus.Probe = { .live }) -> SecurityStatus.HostReport? {
        lock.lock()
        let cached = host
        let start = !running && (cached == nil || now.timeIntervalSince(cached!.at) > Self.ttl)
        if start { running = true }
        lock.unlock()
        if start {
            DispatchQueue.global(qos: .utility).async {
                let report = SecurityStatus.hostReport(probe())
                self.lock.lock()
                self.host = (Date(), report)
                self.running = false
                self.lock.unlock()
            }
        }
        return cached?.report
    }

    /// Fixed /status inputs for paired-phone comparisons, independent of the live host cache.
    struct StatusInputs {
        var host: SecurityStatus.HostReport?
        var components: [SecurityStatus.Component]?
        var now: Date?
        var binary: SecurityStatus.BinaryInfo?
        var update: UpdateNoticeText.Status?
        var tools: LocalToolsText.Status?
    }

    @MainActor var statusInputsForTesting: StatusInputs?

    @MainActor func statusLine(includeUpdates: Bool = true) -> String {
        let fixture = statusInputsForTesting
        // The phone's update card covers only Briglia releases. Omit those
        // inputs before deriving both the summary and its attention reasons.
        return SecurityStatus.summaryLine(
            components: fixture?.components ?? SecurityStatus.components(probeVersions: false),
            host: fixture == nil ? hostReport() : fixture?.host, now: fixture?.now ?? Date(),
            binary: includeUpdates ? (fixture?.binary ?? SecurityStatus.liveBinaryInfo()) : nil,
            update: includeUpdates ? (fixture?.update ?? UpdateNoticeService.liveStatus()) : nil,
            tools: fixture?.tools ?? LocalToolsText.liveStatus())
    }

    func menuPayload() -> [String: Any] {
        SecurityStatus.menuPayload(components: SecurityStatus.components(probeVersions: false),
                                   host: hostReport(), binary: SecurityStatus.liveBinaryInfo(),
                                   update: UpdateNoticeService.liveStatus(),
                                   updateCheckOn: UpdateNoticeStore.snapshot(.live).0.enabled,
                                   tools: LocalToolsText.liveStatus())
    }
}
