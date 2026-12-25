import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Caller-supplied request ids (Mac app plan H11, items 1 and 2).
///
/// A managing program names its own change with `request_id`, so a lost
/// reply can be looked up later, even after a restart, and a retry is never
/// applied twice. Every change that carries such an id is recorded in
/// `settings-pending.json` (`callerRequests`, the last `maxRecords`) by the
/// one settings owner, under its commit token: first as in flight, then
/// with its outcome. An id seen before with the same request digest is
/// answered with the recorded outcome (`duplicate`); the same id with
/// another digest is refused (`request_id_conflict`) and nothing is applied.
///
/// Changes without a caller id are not recorded here: their behaviour is
/// exactly what it was.
enum SettingsCallerRequests {
    /// Outcomes are kept in full for the last `maxRecords` caller ids
    /// (`setup-api result`); older ids keep only their digest and state, up
    /// to `replayWindow`, so a late retry is still answered and never
    /// applied again. Past that window an id is forgotten: a caller uses a
    /// fresh id for every action and reuses one only to retry it after a
    /// lost reply.
    static let maxRecords = 64
    static let replayWindow = 1024
    static let conflictCode = "request_id_conflict"
    static let conflictMessage = "This request id was already used for a different change; nothing was saved. Use a new id for a new change."

    private static let idCharacters = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")

    /// The id format a caller may use: 8–64 of `[A-Za-z0-9._-]`.
    static func isValidID(_ id: String) -> Bool {
        (8...64).contains(id.unicodeScalars.count) && id.unicodeScalars.allSatisfy { idCharacters.contains($0) }
    }

    /// SHA-256 (hex) of the request's canonical JSON (sorted keys), the id
    /// itself left out. nil when the object cannot be serialized.
    static func digest(of request: [String: Any]) -> String? {
        var body = request
        body.removeValue(forKey: "request_id")
        guard JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: What the store knows about an id

    /// The answer `setup-api result` gives (and a duplicate is built from).
    struct Lookup: Equatable {
        /// applied | pending | refused | partial | cancelled | uncertain | unknown
        var state: String
        var ticket: String?
        var what: String?
        var category: String?
        var since: Date?
        var message: String?
        var code: String?
        /// The digest recorded with the id (nil when the id was never
        /// recorded as a caller id).
        var digest: String?
        /// Applying right now (a claimed waiting change).
        var applying = false
    }

    /// Pure: what `doc` says about `id`. A waiting change first (it is
    /// current), then a settled result (authoritative for a waiting change
    /// that was applied, dropped or cancelled since), then the caller
    /// record's own outcome, else unknown.
    static func lookup(_ id: String, in doc: SettingsPendingStore.Document) -> Lookup {
        let record = doc.callerRequests?.last { $0.id == id }
        for (category, slot) in doc.slots {
            // A waiting change carries its own digest, whatever happened to
            // its caller record.
            if let staged = slot.staged, staged.change.id == id {
                return Lookup(state: "pending", ticket: staged.ticket, what: staged.change.label, category: category,
                              since: staged.stagedAt, digest: staged.change.requestDigest ?? record?.digest)
            }
            if let active = slot.active, active.change.id == id {
                return Lookup(state: "pending", ticket: active.ticket, what: active.change.label, category: category,
                              since: active.claimedAt, message: "applying now",
                              digest: active.change.requestDigest ?? record?.digest, applying: true)
            }
        }
        if let result = doc.lastResults.last(where: { $0.clientRequestId == id }) {
            return Lookup(state: apiState(result.state), ticket: result.ticket, what: result.label, category: result.category,
                          message: result.message, code: PickerIntent.isReceipt(id) ? record?.code : nil, digest: record?.digest)
        }
        if let record {
            switch record.state {
            case "in_flight":
                var message = "This change was received; its outcome is not recorded (yet)."
                if record.timedSelector == true {
                    message += " If this persists, start or restart Briglia and check again before saving."
                }
                return Lookup(state: "uncertain", message: message, digest: record.digest)
            case "pending":
                // No longer waiting and no settled result kept: aged out.
                return Lookup(state: "unknown", message: "This change waited and its result is no longer kept.", digest: record.digest)
            default:
                return Lookup(state: apiState(record.state), ticket: record.ticket, message: record.message, code: record.code,
                              digest: record.digest)
            }
        }
        return Lookup(state: "unknown")
    }

    /// A stored result word in the caller's vocabulary.
    static func apiState(_ stored: String) -> String {
        switch stored {
        case "applied", "persisted": return "applied"
        case "pending": return "pending"
        case "partial": return "partial"
        case "uncertain": return "uncertain"
        case "cancelled": return "cancelled"
        default: return "refused"   // busy, refused, dropped, failed
        }
    }

    /// The recorded outcome as a commit result, marked `duplicate`.
    static func duplicateResult(_ lookup: Lookup) -> SettingsCommitResult {
        var r: SettingsCommitResult
        switch lookup.state {
        case "applied": r = SettingsCommitResult(state: .applied, message: lookup.message)
        case "pending": r = SettingsCommitResult(state: .pending, message: lookup.message, ticket: lookup.ticket)
        case "partial": r = SettingsCommitResult(state: .partial, message: lookup.message)
        case "uncertain", "unknown": r = SettingsCommitResult(state: .uncertain, message: lookup.message)
        default:
            r = SettingsCommitResult(state: .refused, message: lookup.message ?? "not saved")
            r.code = lookup.code ?? (lookup.state == "cancelled" ? "cancelled" : nil)
        }
        r.duplicate = true
        return r
    }

    // MARK: The owner's side (under the commit token)

    /// Selftest seam: runs between the admission record and the commit.
    nonisolated(unsafe) static var afterAdmitForTesting: (() async -> Void)?

    /// Admission of a change that carries a caller id. Records it as in
    /// flight when new and returns nil (go ahead); otherwise the answer:
    /// the recorded outcome for the same content, a refusal for another
    /// content, or a refusal when the record cannot be read or written
    /// (an id that cannot be checked is never applied).
    static func admit(_ change: PreparedChange) -> SettingsCommitResult? {
        guard let digest = change.requestDigest else { return nil }
        do {
            return try SettingsPendingStore.update { doc -> SettingsCommitResult? in
                let known = lookup(change.id, in: doc)
                if let recorded = known.digest {
                    if recorded != digest { return conflict() }
                    return duplicateResult(known)
                }
                if known.state != "unknown" {
                    // The id names a change that was not recorded as a
                    // caller's (another origin's id): never the same request.
                    return conflict()
                }
                let timed = change.routePickerProvider != nil && SelectorAdmission.reserved(change.id)
                if timed {
                    if doc.attempts.values.contains(where: { $0.clientRequestId == change.id }) { return conflict() }
                    guard let admission = SelectorAdmission(change.id), admission.closed() == false else {
                        var refusal = SettingsCommitResult.refused("This selection has expired or can't be verified. Reopen the picker or use full settings.")
                        refusal.code = "invalid_value"
                        return refusal
                    }
                }
                var records = doc.callerRequests ?? []
                records.append(.init(id: change.id, digest: digest, timedSelector: timed ? true : nil, state: "in_flight", at: Date()))
                doc.callerRequests = compacted(records)
                return nil
            }
        } catch {
            var r = SettingsCommitResult.refused("The record of this request can't be checked, so nothing was saved (\(error)). Try again.")
            r.code = "settings_unreadable"
            return r
        }
    }

    /// Only during exclusive recovery. A ticket is still actionable, a
    /// journal has its own evidence rules, and a bare admission proves
    /// neither that the settings write happened nor that it didn't.
    static func recoverAdmissions(_ doc: inout SettingsPendingStore.Document) {
        guard var records = doc.callerRequests else { return }
        let journaled = Set(doc.attempts.values.map(\.clientRequestId))
        for index in records.indices where records[index].state == "in_flight" {
            let id = records[index].id
            guard !journaled.contains(id) else { continue }
            if records[index].phonePicker != nil {
                // Authenticated stage and terminal writes already update
                // this record atomically. Never reconstruct a lost decision.
                let stopped = doc.stoppedEarly(records[index])
                records[index].state = stopped ? "refused" : "uncertain"
                records[index].code = stopped ? "busy" : nil
                continue
            }
            let known = lookup(id, in: doc)
            if known.state == "pending" {
                records[index].state = "pending"
                records[index].ticket = known.ticket
            } else if let result = doc.lastResults.last(where: { $0.clientRequestId == id }) {
                records[index].state = result.state
                records[index].ticket = result.ticket
                records[index].message = result.message
            } else {
                records[index].state = "uncertain"
                records[index].message = "Briglia stopped before recording the outcome. Check your settings before saving again."
            }
        }
        doc.callerRequests = records
    }

    /// Retry the receipt once under the same token, never the change.
    /// Persistent failures are reconciled on the next exclusive recovery.
    static func record(_ change: PreparedChange, _ result: SettingsCommitResult) {
        guard change.requestDigest != nil else { return }
        let state: String
        switch result.state {
        case .applied: state = "applied"
        case .pending: state = "pending"
        case .busy: state = "busy"
        case .partial: state = "partial"
        case .uncertain: state = "uncertain"
        case .refused, .error: state = "refused"
        }
        let save: (inout SettingsPendingStore.Document) -> Void = { doc in
            guard var records = doc.callerRequests,
                  let index = records.lastIndex(where: { $0.id == change.id && $0.digest == change.requestDigest }) else { return }
            // Authenticated phone attempts settle only with their journal.
            guard records[index].phonePicker == nil else { return }
            // A picker can settle in the journal or be superseded between
            // staging and recording the initial answer. Settlement wins.
            if PickerIntent.isReceipt(change.id), records[index].state != "in_flight" { return }
            records[index].state = state
            records[index].ticket = result.ticket
            records[index].message = result.state == .applied ? nil : result.message
            records[index].code = result.state == .busy ? "agent_busy" : result.code
            doc.callerRequests = records
        }
        do { try SettingsPendingStore.update(save) } catch {
            if change.routePickerProvider != nil || PickerIntent.isReceipt(change.id) { try? SettingsPendingStore.update(save) }
        }
    }

    /// The last `replayWindow` records, the older ones (beyond the last
    /// `maxRecords`) reduced to id, digest and state.
    static func compacted(_ input: [SettingsPendingStore.CallerRecord]) -> [SettingsPendingStore.CallerRecord] {
        // A still-admissible selector ID must not become new again even
        // under heavy ordinary traffic. Keep its digest until closed.
        let pinned = input.dropLast(replayWindow).filter {
            if PickerIntent.isReceipt($0.id) { return $0.state == "pending" || $0.state == "in_flight" }
            guard $0.timedSelector == true, let admission = SelectorAdmission($0.id) else { return false }
            return admission.closed() != true
        }
        var records = input
        if records.count > replayWindow { records.removeFirst(records.count - replayWindow) }
        for index in records.indices.dropLast(maxRecords) {
            records[index].message = nil
            if !PickerIntent.isReceipt(records[index].id) { records[index].code = nil }
            if records[index].phonePicker == nil { records[index].ticket = nil }
        }
        return pinned + records
    }

    /// The outcome of a caller's change whose forwarded reply was lost:
    /// read from the durable record, digest-aware (another request's
    /// outcome is never this one's). Uncertain when nothing says.
    static func outcomeAfterLostReply(_ change: PreparedChange) -> SettingsCommitResult {
        guard let digest = change.requestDigest, let doc = try? SettingsPendingStore.read() else {
            return SettingsCommitResult(state: .uncertain,
                message: "The connection to Briglia was lost after the change was sent; the result is unknown. Check the setting before saving it again.")
        }
        let known = lookup(change.id, in: doc)
        if let recorded = known.digest, recorded != digest { return conflict() }
        guard known.digest != nil, known.state != "unknown" else {
            return SettingsCommitResult(state: .uncertain,
                message: "The connection to Briglia was lost after the change was sent, and no outcome is recorded for it yet. Ask again with setup-api result.")
        }
        var result = duplicateResult(known)
        result.duplicate = false
        result.fromRecord = true
        return result
    }

    private static func conflict() -> SettingsCommitResult {
        var r = SettingsCommitResult.refused(conflictMessage)
        r.code = conflictCode
        return r
    }
}
