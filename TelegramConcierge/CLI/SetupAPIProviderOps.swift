import Foundation

/// Provider operations a managing program needs (Mac app plan H11, F10):
/// the outcome of a change by the caller's own request id, the waiting
/// changes, the cancel of a waiting change by its ticket, the OpenRouter
/// setup default and the host the configured model runs on, and the list of
/// these capabilities.
extension SetupAPICore {
    /// What this CLI offers a managing program beyond `host_api` (reported
    /// by `status` and `discover`).
    /// The `apply` sections a request with `request_id` may carry: their
    /// preparation changes nothing durable before the owner admits the id.
    static let callerIDSections: Set<String> = ["provider", "openrouter_pin", "server", "openai", "serper", "jina", "identity", "route_picker"]

    /// 0.2.80: `siwc_attempt_ids` (the sign-in actions that name an attempt,
    /// and `pending` on every answer about one), `telegram_remove` (the
    /// guarded bot removal verb), `unpair_checked` (the guarded phone removal
    /// by pairing id, every answer marked `checked`), and on macOS, when this
    /// process can read its own code, `responder_cdhash`.
    static let capabilities: [String] = {
        var list = [
            "request_id", "settings_result", "settings_cancel", "settings_pending",
            "key_address_rule", "server_models", "openrouter_setup_default", "packs_setup",
            "siwc_attempt_ids", "telegram_remove", "unpair_checked", "unified_updates",
        ]
        if ResponderIdentity.cdhash != nil { list.append("responder_cdhash") }
        list += ["route_picker_v1", "route_picker_hosts"]
        return list
    }()

    private static func okPayload() -> [String: Any] { ["schema": schemaVersion, "ok": true] }

    private static func isoDate(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    // MARK: request_id before preparation

    /// Keep the store's synchronous file read and process lock off the Swift executor.
    private static func readCallerDocument() async -> SettingsPendingStore.Document? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: try? SettingsPendingStore.read())
            }
        }
    }

    /// Only an initially unknown or unreadable request can proceed to the
    /// owner's admission check. Once a duplicate is seen, even losing the
    /// record during the wait must answer that duplicate.
    static func knownCallerRequest(
        _ id: String, digest: String, waitForOutcome: Bool,
        read: () async -> SettingsPendingStore.Document? = readCallerDocument,
        now: () -> ContinuousClock.Instant = { .now },
        sleepUntil: (ContinuousClock.Instant) async throws -> Void = { try await Task.sleep(until: $0, clock: .continuous) }
    ) async -> [String: Any]? {
        guard var doc = await read() else { return nil }
        var known = SettingsCallerRequests.lookup(id, in: doc)
        guard known.state != "unknown" || known.digest != nil else { return nil }
        if known.digest != digest { return callerConflictReply(id) }

        // A concurrent apply can see the admission before the writer saves
        // its outcome. Tickets and settled results (even uncertain ones)
        // take precedence over a stale in-flight record on every snapshot.
        let deadline = now().advanced(by: .seconds(1))
        var delayMS = 10
        for _ in 0..<12 {
            guard waitForOutcome, known.state == "uncertain",
                  let record = doc.callerRequests?.last(where: { $0.id == id }),
                  record.state == "in_flight", record.timedSelector != true,
                  !doc.lastResults.contains(where: { $0.clientRequestId == id }) else { break }
            let wake = now().advanced(by: .milliseconds(delayMS))
            guard !Task.isCancelled, wake < deadline else { break }
            do { try await sleepUntil(wake) } catch { break }
            guard !Task.isCancelled, now() < deadline, let next = await read() else { break }
            let outcome = SettingsCallerRequests.lookup(id, in: next)
            guard let recorded = outcome.digest else { break }
            if recorded != digest { return callerConflictReply(id) }
            doc = next
            known = outcome
            delayMS = min(delayMS * 2, 100)
        }
        return callerOutcomeReply(known, id: id, duplicate: true)
    }

    static func callerConflictReply(_ id: String) -> [String: Any] {
        var r = errorResponse(code: SettingsCallerRequests.conflictCode, message: SettingsCallerRequests.conflictMessage)
        r["applied"] = [String]()
        r["request_id"] = id
        return r
    }

    /// The one rendering of a caller's change from its record (a duplicate,
    /// a race the owner detected, a lost reply): `state` always, the waiting
    /// change's ticket, what and since, and for a change not saved its
    /// `error`. `ok` is true for applied and pending.
    static func callerOutcomeReply(_ known: SettingsCallerRequests.Lookup, id: String, duplicate: Bool) -> [String: Any] {
        let ok = known.state == "applied" || known.state == "pending"
        var r: [String: Any] = ["schema": schemaVersion, "ok": ok, "request_id": id, "state": known.state]
        if duplicate { r["duplicate"] = true }
        if let ticket = known.ticket { r["ticket"] = ticket }
        if let what = known.what { r["what"] = what }
        if let category = known.category { r["category"] = category }
        if let since = known.since { r["since"] = isoDate(since) }
        if known.applying { r["applying"] = true }
        if ok {
            if let message = known.message { r["message"] = message }
        } else {
            let code = known.code ?? (known.state == "cancelled" ? "cancelled" : known.state == "uncertain" || known.state == "unknown" ? "uncertain" : "refused")
            r["error"] = ["code": code, "message": known.message ?? "This change was not saved."]
            r["applied"] = [String]()
        }
        return r
    }

    /// The caller's change as its durable record now has it (after an
    /// owner-detected duplicate or a lost reply), or nil.
    static func recordedCallerOutcome(_ id: String) -> SettingsCallerRequests.Lookup? {
        guard let doc = try? SettingsPendingStore.read() else { return nil }
        let known = SettingsCallerRequests.lookup(id, in: doc)
        return known.digest == nil ? nil : known
    }

    /// The reply for a change the record answers (an owner-detected
    /// duplicate, an outcome read back after a lost reply): the record read
    /// again, digest checked; when it cannot be read now, an explicit
    /// `uncertain`, never this retry's own preparation.
    static func recordedCallerReply(_ id: String, digest: String?, duplicate: Bool) -> [String: Any] {
        guard let known = recordedCallerOutcome(id) else {
            let unread = SettingsCallerRequests.Lookup(state: "uncertain",
                message: "This change is recorded, but its outcome could not be read just now. Ask again with setup-api result.")
            return callerOutcomeReply(unread, id: id, duplicate: duplicate)
        }
        if let digest, known.digest != digest { return callerConflictReply(id) }
        return callerOutcomeReply(known, id: id, duplicate: duplicate)
    }

    // MARK: setup-api result

    /// `setup-api result {"request_id"}`: what the durable record says about
    /// a change, read-only. `unknown`: no record (aged out after
    /// `SettingsCallerRequests.maxRecords` newer caller ids or
    /// `SettingsPendingStore.maxResults` newer results, still in flight
    /// without a record, or never received).
    static func result(_ request: [String: Any]) -> [String: Any] {
        guard let id = request["request_id"] as? String, SettingsCallerRequests.isValidID(id) else {
            return errorResponse(code: "invalid_value",
                                 message: "request_id must be 8–64 characters of A–Z, a–z, 0–9, '.', '_' or '-'")
        }
        // Sample before reading. If time has closed admission, serialize
        // behind any owner that saw it open but hasn't recorded the ID yet.
        let closed = SelectorAdmission(id)?.closed() == true
        let doc: SettingsPendingStore.Document
        do { doc = try closed ? SettingsPendingStore.serializedRead() : SettingsPendingStore.read() } catch {
            return errorResponse(code: "settings_unreadable", message: "\(error)")
        }
        let found = SettingsCallerRequests.lookup(id, in: doc)
        var payload = okPayload()
        payload["request_id"] = id
        payload["state"] = found.state
        if closed, found.state == "unknown", found.digest == nil,
           !doc.attempts.values.contains(where: { $0.clientRequestId == id }) {
            payload["admission_closed"] = true
        }
        if found.state == "uncertain" {
            payload["in_flight"] = doc.callerRequests?.last(where: { $0.id == id })?.state == "in_flight"
        }
        if let ticket = found.ticket { payload["ticket"] = ticket }
        if let what = found.what { payload["what"] = what }
        if let category = found.category { payload["category"] = category }
        if let since = found.since { payload["since"] = isoDate(since) }
        if let message = found.message { payload["message"] = message }
        if let code = found.code { payload["code"] = code }
        if found.applying { payload["applying"] = true }
        return payload
    }

    // MARK: setup-api cancel

    /// `setup-api cancel {"ticket"}`: cancels a waiting change. The running
    /// owner does it; with none running, this process does it under a short
    /// instance lease (the settings owner for that moment).
    @MainActor
    static func cancel(_ request: [String: Any]) async -> [String: Any] {
        guard let ticket = request["ticket"] as? String, !ticket.isEmpty, ticket.count <= 100 else {
            return errorResponse(code: "invalid_value", message: "cancel needs the waiting change's 'ticket'")
        }
        switch await SettingsClient.cancel(ticket: ticket) {
        case .cancelled:
            var payload = okPayload()
            payload["state"] = "cancelled"
            payload["ticket"] = ticket
            return payload
        case .notFound:
            return errorResponse(code: "not_found", message: "No waiting change has this ticket (it was applied, replaced or cancelled already).")
        case .alreadyApplying:
            return errorResponse(code: "already_applying", message: "This change is being applied now and can no longer be cancelled.")
        case .refused(let why):
            return errorResponse(code: "refused", message: why)
        case .uncertain(let why):
            return errorResponse(code: "uncertain", message: why)
        }
    }

    // MARK: status additions

    /// The waiting changes (`status.settings_pending`): a list, or
    /// "not_known" when the store cannot be read.
    static func settingsPendingStatus() -> Any {
        guard let doc = try? SettingsPendingStore.read() else { return "not_known" }
        var out: [[String: Any]] = []
        for category in doc.slots.keys.sorted() {
            guard let slot = doc.slots[category] else { continue }
            if let staged = slot.staged {
                out.append(["ticket": staged.ticket, "request_id": staged.change.id, "what": staged.change.label,
                            "category": category, "since": isoDate(staged.stagedAt), "state": "waiting"])
            }
            if let active = slot.active {
                out.append(["ticket": active.ticket, "request_id": active.change.id, "what": active.change.label,
                            "category": category, "since": isoDate(active.claimedAt), "state": "applying"])
            }
        }
        return out
    }

    /// The model and host a first OpenRouter key gets (plan F10): what
    /// `apply` pins when exactly this model is saved.
    static func openRouterSetupDefault() -> [String: Any] {
        let model = ProviderProfiles.openRouterSetupDefaultModel
        let preset = OpenRouterPresets.preset(forModel: model)
        return ["model": model,
                "host": preset?.autoHost ?? OpenRouterProviderPin.setupDefaultHost,
                "host_name": preset?.autoHostName ?? OpenRouterProviderPin.setupDefaultHostName,
                // What the provider section must carry for the host to be
                // pinned (as quick setup and the menu send it).
                "apply_fields": ["preset_host_pin": true]]
    }

    /// The host the configured OpenRouter model runs on, from one store
    /// snapshot: pinned hosts, automatic (OpenRouter chooses), or not known
    /// (the saved per-model hosts cannot be read).
    static func openRouterHostStatus(_ store: [String: String]) -> [String: Any]? {
        guard let model = OpenRouterPinMap.effectiveORModel(store) else { return nil }
        if OpenRouterPinMap.legacySlugs(store).isEmpty, !OpenRouterPinMap.state(store).isReadable {
            return ["choice": "not_known"]
        }
        guard let pins = OpenRouterPinMap.effectivePin(store, model: model), !pins.isEmpty else {
            return ["choice": "automatic"]
        }
        return ["choice": "pinned", "pins": pins, "names": pins.map { OpenRouterPresets.hostName($0) }]
    }
}

/// The cancel of a waiting change (Mac app plan H11, item 1).
enum SettingsCancelOutcome: Equatable {
    case cancelled
    case notFound
    case alreadyApplying
    /// Nothing was done (no owner could be reached, or the store failed).
    case refused(String)
    /// The request reached the owner; its answer was lost.
    case uncertain(String)
}

extension SettingsClient {
    /// Cancels a waiting change by ticket: the running owner does it, or —
    /// when none runs — this process under a short instance lease, as a
    /// local commit would (replacement lock shared, then the lease).
    @MainActor
    static func cancel(ticket: String) async -> SettingsCancelOutcome {
        await OfflineCommitQueue.acquire()
        var queueHeld = true
        defer { if queueHeld { OfflineCommitQueue.release() } }
        if InstanceLease.isHeldInThisProcess { return cancelLocally(ticket) }
        let replacement: ProfileFileLock?
        switch MemoryReplacementLock.shared(waitSeconds: MemoryReplacementLock.standaloneWaitSeconds) {
        case .admitted(let lock): replacement = lock
        case .busy: return .refused(MemoryReplacementLock.busyMessage)
        case .failed(let why): return .refused(why)
        }
        switch await InstanceLease.acquire(label: "settings-cancel", waitSeconds: leaseWaitSecondsForTesting ?? 2) {
        case .success(let lease):
            defer { lease.release(); replacement?.release() }
            return cancelLocally(ticket)
        case .failure:
            replacement?.release()
            queueHeld = false
            OfflineCommitQueue.release()
            return await forwardCancel(ticket)
        }
    }

    @MainActor
    static func cancelLocally(_ ticket: String) -> SettingsCancelOutcome {
        // A claim left by an owner that is gone is put back first (as a
        // local commit does), so it is never "already applying" when
        // nothing applies it.
        do { try SettingsRecovery.run() } catch {
            return .refused("The waiting settings changes can't be read (\(error)).")
        }
        do {
            switch try SettingsWriter.cancelStaged(ticket: ticket) {
            case "cancelled": return .cancelled
            case "already applying": return .alreadyApplying
            default: return .notFound
            }
        } catch {
            return .refused("The waiting settings changes can't be read (\(error)).")
        }
    }

    /// The running owner's `settings_cancel`, retried while a daemon starts
    /// (its lease precedes its socket).
    static func forwardCancel(_ ticket: String) async -> SettingsCancelOutcome {
        let deadline = ProcessInfo.processInfo.systemUptime + (socketRetrySecondsForTesting ?? 20)
        while true {
            do {
                let reply = try await Task.detached {
                    try OwnerSocket.request(["type": "settings_cancel", "ticket": ticket], timeout: 10)
                }.value
                let message = reply["message"] as? String ?? ""
                if reply["state"] as? String == "applied", message == "cancelled" { return .cancelled }
                if message == "already applying" { return .alreadyApplying }
                if message == "not found" { return .notFound }
                return .refused(message.isEmpty ? "not cancelled" : message)
            } catch OwnerSocket.Failure.unavailable {
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    return .refused("Briglia is starting or stopping; nothing was cancelled — try again in a moment.")
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            } catch OwnerSocket.Failure.nack(let why) {
                return .refused(why)
            } catch {
                return .uncertain("The connection to Briglia was lost after the cancel was sent; read the waiting changes again.")
            }
        }
    }
}
