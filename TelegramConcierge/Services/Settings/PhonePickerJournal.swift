import BrigliaLink
import Foundation

extension PhonePickerReservation {
    private typealias Document = SettingsPendingStore.Document
    private typealias DeniedJournal = PhonePrivateFile.Unknown

    func admit(check: () throws -> Void) throws {
        try SettingsPendingStore.update { doc in
            try check()
            guard doc.callerRequests?.contains(where: { $0.id == id }) != true,
                  doc.attempts.values.allSatisfy({ $0.clientRequestId != id }),
                  doc.lastResults.allSatisfy({ $0.clientRequestId != id }),
                  doc.picker?.id != id, SettingsCallerRequests.lookup(id, in: doc).state == "unknown"
            else { throw DeniedJournal() }
            var records = doc.callerRequests ?? []
            records.append(.init(id: id, digest: intent.digest, phonePicker: binding, state: "in_flight", at: Date()))
            doc.callerRequests = SettingsCallerRequests.compacted(records)
        }
    }

    /// How a choice ended, for one that comes again and for one whose last
    /// step failed. The phone keeps it, and asks for no other change, until
    /// it hears that. The settings are reserved for this answer, so nobody
    /// is still at work on the choice. Never creates a record or a change.
    func ended() throws -> AssistantOperationResult.Code { try SettingsPendingStore.update { try ended(in: &$0) } }

    private func ended(in doc: inout Document) throws -> AssistantOperationResult.Code {
        if let code = try? outcome(in: doc) { return code }
        if let record = try? record(in: doc), doc.stoppedEarly(record),
           let i = doc.callerRequests?.firstIndex(where: { $0.id == id }) {
            doc.callerRequests?[i].state = "refused"
            doc.callerRequests?[i].code = AssistantOperationResult.Code.busy.rawValue
            return .busy
        }
        // An attempt is settled from its own evidence at the next start.
        guard !doc.attempts.values.contains(where: { $0.clientRequestId == id }),
              !doc.slots.values.contains(where: { $0.active?.change.id == id || $0.staged?.change.id == id })
        else { throw DeniedJournal() }
        // Nothing says what became of it: it stopped before its record, or
        // the record is gone. The phone then shows what is chosen now.
        return .expired
    }

    private func record(in doc: Document) throws -> SettingsPendingStore.CallerRecord {
        let matches = (doc.callerRequests ?? []).filter { $0.id == id }
        guard matches.count == 1, let record = matches.first, record.digest == intent.digest,
              record.phonePicker == binding, record.message == nil else { throw DeniedJournal() }
        return record
    }

    func outcome(in doc: SettingsPendingStore.Document) throws -> AssistantOperationResult.Code {
        let record = try record(in: doc)
        guard record.pickerAttempt == nil, !doc.attempts.values.contains(where: { $0.clientRequestId == id }),
              let raw = record.code, let code = AssistantOperationResult.Code(rawValue: raw) else { throw DeniedJournal() }
        if record.state == "pending" {
            guard code == .pending, let ticket = record.ticket else { throw DeniedJournal() }
            try requireWaiting(in: doc, ticket: ticket, attempt: nil)
        } else {
            let results = doc.lastResults.filter { $0.clientRequestId == id }
            guard !doc.slots.values.contains(where: { $0.active?.change.id == id || $0.staged?.change.id == id }),
                  ["applied", "persisted", "failed", "refused", "dropped", "cancelled"].contains(record.state),
                  results.count <= 1, results.allSatisfy({
                      $0.ticket == record.ticket && $0.category == "ai" && $0.state == record.state &&
                      $0.label == "AI selection" && $0.message == nil
                  }),
                  doc.picker?.id != id || (doc.picker?.code == raw &&
                      doc.picker?.body.utf8.elementsEqual(intent.body.utf8) == true),
                  code != .pending, (code == .applied) == ["applied", "persisted"].contains(record.state)
            else { throw DeniedJournal() }
        }
        return code
    }

    func requireWaiting(in doc: SettingsPendingStore.Document, ticket: String, attempt: String?) throws {
        let caller = try record(in: doc)
        guard UUID(uuidString: ticket)?.uuidString == ticket, caller.state == "pending",
              caller.code == "pending", caller.ticket == ticket,
              caller.pickerAttempt == nil, doc.picker?.id == id, doc.picker?.code == "pending",
              doc.picker?.body.utf8.elementsEqual(intent.body.utf8) == true,
              doc.lastResults.allSatisfy({ $0.clientRequestId != id }),
              doc.attempts.values.allSatisfy({ $0.clientRequestId != id }),
              let slot = doc.slots["ai"] else { throw DeniedJournal() }
        let waiting: PreparedChange
        if let attempt {
            guard slot.staged == nil, let active = slot.active, active.attempt == attempt, active.state == "claimed",
                  active.ticket == ticket else { throw DeniedJournal() }
            waiting = active.change
        } else {
            guard let staged = slot.staged, staged.ticket == ticket, slot.active == nil else { throw DeniedJournal() }
            waiting = staged.change
        }
        guard waiting.validFormat, waiting.id == id, waiting.requestDigest == intent.digest,
              waiting.pickerIntent?.phone == binding, waiting.pickerIntent?.authority == intent.authority,
              waiting.pickerIntent?.body.utf8.elementsEqual(intent.body.utf8) == true,
              waiting.writes.isEmpty, waiting.deletes.isEmpty else { throw DeniedJournal() }
    }

    private func requireNew(in doc: Document) throws {
        let caller = try record(in: doc)
        guard caller.state == "in_flight", caller.ticket == nil, caller.pickerAttempt == nil,
              caller.code == nil, doc.slots.values.allSatisfy(\.isEmpty), doc.picker?.id != id,
              doc.attempts.values.allSatisfy({ $0.category != "ai" }),
              doc.lastResults.allSatisfy({ $0.clientRequestId != id }) else { throw DeniedJournal() }
    }

    func stage(in doc: inout SettingsPendingStore.Document, ticket: String) throws {
        try requireNew(in: doc)
        guard let i = doc.callerRequests?.firstIndex(where: { $0.id == id }) else { throw DeniedJournal() }
        doc.callerRequests?[i].state = "pending"
        doc.callerRequests?[i].code = "pending"
        doc.callerRequests?[i].ticket = ticket
    }

    func begin(in doc: inout SettingsPendingStore.Document, attempt: String, ticket: String?) throws {
        if let ticket { try requireWaiting(in: doc, ticket: ticket, attempt: attempt) }
        else { try requireNew(in: doc) }
        guard doc.attempts[attempt] == nil, doc.attempts.values.allSatisfy({ $0.category != "ai" }),
              let i = doc.callerRequests?.firstIndex(where: { $0.id == id }) else { throw DeniedJournal() }
        doc.callerRequests?[i].pickerAttempt = attempt
    }

    /// Only call after a write-free refusal. A visible intent or a stage
    /// that raced cancellation always wins, including after a rename error.
    func refuse(_ code: AssistantOperationResult.Code) throws -> AssistantOperationResult.Code {
        try SettingsPendingStore.update { doc in
            let caller = try record(in: doc)
            if caller.state != "in_flight" { return try outcome(in: doc) }
            guard !code.ok, caller.pickerAttempt == nil, caller.ticket == nil,
                  !doc.attempts.values.contains(where: { $0.clientRequestId == id }),
                  let i = doc.callerRequests?.firstIndex(where: { $0.id == id }) else { throw DeniedJournal() }
            doc.callerRequests?[i].state = "refused"
            doc.callerRequests?[i].code = code.rawValue
            return code
        }
    }
}

extension SettingsPendingStore.Document {
    /// An attempt is written into this file before the settings change. A
    /// phone's choice that stopped without one has changed nothing.
    func stoppedEarly(_ record: SettingsPendingStore.CallerRecord) -> Bool {
        let id = record.id
        return record.phonePicker != nil && record.state == "in_flight" && record.pickerAttempt == nil &&
            record.ticket == nil && record.code == nil && picker?.id != id &&
            !attempts.values.contains { $0.clientRequestId == id } && !lastResults.contains { $0.clientRequestId == id } &&
            !slots.values.contains { $0.active?.change.id == id || $0.staged?.change.id == id }
    }

    /// An attempt marker proves the write only for this exact caller,
    /// active ticket and canonical selection. Never infer success from a
    /// pending projection or from a marker for another caller.
    func matchesPhoneAttempt(_ attempt: String, _ journal: SettingsPendingStore.Attempt) -> Bool {
        let id = journal.clientRequestId
        guard let binding = journal.phonePicker, binding.valid, journal.attempt == attempt, journal.category == "ai",
              UUID(uuidString: attempt)?.uuidString == attempt,
              lastResults.allSatisfy({ $0.clientRequestId != id }),
              PickerIntent.isReceipt(id), !journal.authEffect, journal.label == "AI selection",
              journal.siwcEffects?.isEmpty != false, journal.steps.first == "intent",
              let caller = callerRequests?.first(where: { $0.id == id }),
              callerRequests?.filter({ $0.id == id }).count == 1,
              caller.phonePicker == binding, caller.pickerAttempt == attempt, caller.ticket == journal.ticket,
              caller.message == nil,
              picker?.id == id, picker?.code == "pending", let body = picker?.body,
              OpenRouterPinMap.sha256(body) == caller.digest else { return false }
        if let ticket = journal.ticket {
            guard journal.operation == "pending-apply", caller.state == "pending", caller.code == "pending",
                  UUID(uuidString: ticket)?.uuidString == ticket,
                  let claim = slots["ai"]?.active, claim.attempt == attempt, claim.ticket == ticket,
                  ["claimed", "persisted"].contains(claim.state),
                  claim.change.validFormat, claim.change.id == id, claim.change.requestDigest == caller.digest,
                  claim.change.pickerIntent?.phone == binding,
                  claim.change.pickerIntent?.body.utf8.elementsEqual(body.utf8) == true else { return false }
        } else if journal.operation != "commit" || caller.state != "in_flight" || caller.code != nil { return false }
        return true
    }
}
