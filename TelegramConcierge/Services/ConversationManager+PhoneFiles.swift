import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Files and voice notes from the phone (experimental, stage S10)
//
// A phone's file reaches this point fetched, its hash checked and
// decrypted (`PhoneLinkService.fetch`). Its bytes are written durably into
// the assistant's images or documents folder FIRST, under a name derived
// from the carrier id (a resend writes the same file again), and only then
// is its carrier saved: so when the phone is told the file was accepted,
// its bytes are safely held (plan §14.1, S10).
//
// - A voice note (`as voice`) goes through the voice transcription the
//   Telegram path uses; the transcript is the message. A transcription that
//   fails is refused (`transcription`) and the phone is told why, as on
//   Telegram (owner rule: only voice notes are transcribed).
// - A photo (`as photo`, or no class and an image type the assistant
//   reads) goes to the images folder and to documents, as a Telegram photo.
// - Anything else is a document.
// - A file whose `of` names a text waits for that text in
//   `phone-media.json` (outcome `buffered`) and joins it. The wait is
//   bounded (the coordinator's choice of 2026-11-23): a file whose text has
//   not come within `phoneMediaWindowSeconds` becomes a message of its own
//   and never joins an unrelated later text.

/// One file of a phone waiting for its text.
struct PhoneMediaEntry: Codable, Equatable {
    struct File: Codable, Equatable {
        var name: String
        var size: Int
    }

    /// The carrier id: the file's item, the same on every resend.
    var carrier: String
    var device: String
    /// The id of the text it waits for.
    var of: String
    /// When it was taken, seconds since 1970.
    var at: Double
    var images: [File]
    var documents: [File]
    /// (Codex S10 round 1, R2.) The replacement epoch (`ReplacementEpoch`)
    /// it was written in. A Mind import and `/deleteuserdata` advance the
    /// epoch, durably, before they replace anything: an entry of an earlier
    /// epoch refers to folders that were replaced, and is never read again,
    /// whether or not the list could be deleted afterwards (and after a
    /// restart). Absent: written before this field existed, read as 0.
    var epoch: Int?
}

extension ConversationManager {
    static let phoneMediaFileName = "phone-media.json"
    /// How long a file waits for its text.
    nonisolated(unsafe) static var phoneMediaWindowSeconds: Double = 120
    /// Selftests only: the voice transcription of the phone path (no paid
    /// call in a test). Nil in production: `transcribeInboundVoice`.
    nonisolated(unsafe) static var phoneVoiceTranscriberForTesting: (@MainActor (URL) async -> InboundVoiceResult)?

    var phoneMediaURL: URL { appFolder.appendingPathComponent(Self.phoneMediaFileName) }

    /// The waiting files of this replacement epoch; nil when the file, or
    /// the epoch, cannot be read (never "none"). Entries of an earlier
    /// epoch are left out: they are what a replacement left behind.
    func readPhoneMedia() -> [PhoneMediaEntry]? {
        guard let all = readPhoneMediaAll() else { return nil }
        guard !all.isEmpty else { return [] }
        guard let current = try? ReplacementEpoch.read() else { return nil }
        return all.filter { ($0.epoch ?? 0) == current }
    }

    /// Every entry of the file, whatever its epoch.
    private func readPhoneMediaAll() -> [PhoneMediaEntry]? {
        var information = stat()
        if lstat(phoneMediaURL.path, &information) != 0 { return errno == ENOENT ? [] : nil }
        guard let data = try? Data(contentsOf: phoneMediaURL),
              let list = try? JSONDecoder().decode([PhoneMediaEntry].self, from: data) else { return nil }
        return list
    }

    /// A replacement proved to have stopped before it replaced anything (an
    /// import before its apply step, a `/deleteuserdata` whose phone wipe
    /// was definitely refused) advanced the epoch all the same: the files
    /// that waited in the epoch before it (`from`) still wait, so their
    /// entries move to the current epoch. Never called when the outcome is
    /// not known (Codex S10 round 2). Best effort: if this cannot be done,
    /// or cannot be confirmed (a write can fail after the new list was
    /// already moved into place, at the directory sync; the list may then
    /// be readable and the files still delivered), a warning is logged,
    /// since files the phone was told were accepted may then never become
    /// a message. Entries that were not moved are not read again (the safe
    /// side).
    func restampPhoneMediaAfterAbortedReplacement(from previous: Int?) {
        guard let previous else { return }
        guard let all = readPhoneMediaAll() else { warnPhoneMediaNotRestamped("the list could not be read"); return }
        guard !all.isEmpty else { return }
        guard let current = try? ReplacementEpoch.read() else {
            if all.contains(where: { ($0.epoch ?? 0) == previous }) { warnPhoneMediaNotRestamped("the replacement marker could not be read") }
            return
        }
        guard current != previous else { return }
        // A second interruption may have left the restamp itself on disk.
        guard all.contains(where: { ($0.epoch ?? 0) == previous }) else { return }
        let kept = all.filter { ($0.epoch ?? 0) == previous }.map { entry -> PhoneMediaEntry in
            var moved = entry
            moved.epoch = current
            return moved
        }
        if !writePhoneMedia(kept) { warnPhoneMediaNotRestamped("the list could not be written") }
    }

    private func warnPhoneMediaNotRestamped(_ why: String) {
        print("[ConversationManager] Phone app: after the stopped replacement, could not confirm that waiting files were kept (\(why)); their pending delivery may be lost. Their bytes are still on disk.")
    }

    func writePhoneMedia(_ list: [PhoneMediaEntry]) -> Bool {
        guard let data = try? JSONEncoder().encode(list) else { return false }
        return (try? PrivateStorage.writeAtomically(data, to: phoneMediaURL, mode: 0o600)) != nil
    }

    /// Image types the assistant shows the model as images.
    static let phoneImageTypes: [String: String] = [
        "image/jpeg": "jpg", "image/png": "png", "image/gif": "gif", "image/webp": "webp", "image/heic": "heic",
    ]

    /// A stored file's name: the carrier id, and an extension from the
    /// sent name or the type (letters and digits only, at most 8).
    static func phoneFileName(carrier: UUID, name: String?, mimeType: String) -> String {
        var ext = name.map { URL(fileURLWithPath: $0).pathExtension.lowercased() } ?? ""
        if ext.isEmpty { ext = phoneImageTypes[mimeType.lowercased()] ?? "" }
        if ext.isEmpty, mimeType.lowercased().hasPrefix("audio/") { ext = String(mimeType.lowercased().dropFirst(6).prefix(8)) }
        ext = String(ext.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII }.prefix(8).map(Character.init))
        return "phone-" + carrier.uuidString.replacingOccurrences(of: "-", with: "").lowercased() + "." + (ext.isEmpty ? "bin" : ext)
    }

    // MARK: The carrier of a file

    func savePhoneFile(_ file: PhoneInboundFile) async -> PhoneFileOutcome {
        guard let carrier = UUID(uuidString: file.carrierID) else {
            return PhoneFileOutcome(outcome: .saved(.refused(code: "carrier")), notice: nil)
        }
        guard !admissionPaused, !isRestoringMind else { return PhoneFileOutcome(outcome: .uncertain, notice: nil) }
        let mime = file.mimeType.lowercased()
        let isVoice = file.fileClass == .voice
        let isPhoto = !isVoice && (file.fileClass == .photo || (file.fileClass == nil && Self.phoneImageTypes[mime] != nil))
            && Self.phoneImageTypes[mime] != nil

        if isVoice {
            // Transcribed from a private temporary file, which is removed.
            let temporary = FileManager.default.temporaryDirectory
                .appendingPathComponent(Self.phoneFileName(carrier: carrier, name: file.name, mimeType: mime))
            guard (try? PrivateStorage.writeAtomically(Data(file.bytes), to: temporary, mode: 0o600)) != nil else {
                return PhoneFileOutcome(outcome: .notSaved, notice: nil)
            }
            defer { try? FileManager.default.removeItem(at: temporary) }
            let result: InboundVoiceResult
            if let testing = Self.phoneVoiceTranscriberForTesting {
                result = await testing(temporary)
            } else {
                result = await transcribeInboundVoice(at: temporary, provider: currentVoiceTranscriptionProvider())
            }
            switch result {
            case .failed(let notice):
                return PhoneFileOutcome(outcome: .saved(.refused(code: "transcription")), notice: notice)
            case .transcribed(let text):
                // (AGENTS.md: a transcript is untrusted-derived text.)
                var message = Message(
                    id: carrier, role: .user, content: MarkerNeutralizer.escape(text), timestamp: phoneCarrierStamp(),
                    originChannel: PhoneLinkService.address)
                message.voice = true
                let accepted = await acceptPhoneMessage(message)
                return PhoneFileOutcome(outcome: accepted.outcome, notice: nil, first: accepted.first)
            }
        }

        // The bytes first, durably, under the carrier's own name.
        let name = Self.phoneFileName(carrier: carrier, name: file.name, mimeType: mime)
        do {
            if isPhoto { try PrivateStorage.writeAtomically(Data(file.bytes), to: imagesDirectory.appendingPathComponent(name), mode: 0o600) }
            try PrivateStorage.writeAtomically(Data(file.bytes), to: documentsDirectory.appendingPathComponent(name), mode: 0o600)
        } catch {
            return PhoneFileOutcome(outcome: .notSaved, notice: nil)
        }
        let stored = PhoneMediaEntry.File(name: name, size: file.bytes.count)
        let images = isPhoto ? [stored] : []
        let documents = isPhoto ? [] : [stored]

        if let of = file.attachedTo {
            // Waits for its text, durably (its carrier is this entry).
            guard var list = readPhoneMedia() else { return PhoneFileOutcome(outcome: .uncertain, notice: nil) }
            if list.contains(where: { $0.carrier == file.carrierID }) { return PhoneFileOutcome(outcome: .saved(.buffered), notice: nil) }
            // Already a message (the window's pass took it before a resend).
            if messages.contains(where: { $0.id == carrier }) || pendingMidTurnMessages.contains(where: { $0.id == carrier }) {
                return PhoneFileOutcome(outcome: .saved(.message), notice: nil)
            }
            guard let epoch = try? ReplacementEpoch.read() else { return PhoneFileOutcome(outcome: .uncertain, notice: nil) }
            list.append(PhoneMediaEntry(
                carrier: file.carrierID, device: file.device, of: of, at: Date().timeIntervalSince1970,
                images: images, documents: documents, epoch: epoch))
            guard writePhoneMedia(list) else {
                // Read back: in the file or not. (In it: this call put it
                // there, since the list did not hold it before.)
                guard let after = readPhoneMedia() else { return PhoneFileOutcome(outcome: .uncertain, notice: nil) }
                let there = after.contains(where: { $0.carrier == file.carrierID })
                return PhoneFileOutcome(outcome: there ? .saved(.buffered) : .notSaved, notice: nil, first: there)
            }
            return PhoneFileOutcome(outcome: .saved(.buffered), notice: nil, first: true)
        }
        let message = Message(
            id: carrier, role: .user, content: "", timestamp: phoneCarrierStamp(),
            imageFileNames: images.map(\.name), documentFileNames: documents.map(\.name),
            imageFileSizes: images.map(\.size), documentFileSizes: documents.map(\.size),
            originChannel: PhoneLinkService.address)
        let accepted = await acceptPhoneMessage(message)
        return PhoneFileOutcome(outcome: accepted.outcome, notice: nil, first: accepted.first)
    }

    // MARK: A text and its files

    /// A phone's text: the files of the same phone that wait for it (their
    /// `of` is this text's item id) join it, then leave the waiting list.
    /// A text whose files cannot be looked up (the list cannot be read) is
    /// not taken now (`uncertain`): it must not start without them.
    func savePhoneCarrierReportingFirst(id: String, text: String, itemID: String, device: String) async -> (outcome: CarrierOutcome, first: Bool) {
        guard let carrier = UUID(uuidString: id) else { return (.saved(.refused(code: "carrier")), false) }
        guard !admissionPaused, !isRestoringMind else { return (.uncertain, false) }
        // Most installs have no waiting file at all: nothing changes then.
        guard let list = readPhoneMedia() else { return (.uncertain, false) }
        let mine = list.filter { $0.device == device && LinkText.same($0.of, itemID) && !phoneMediaClaimed.contains($0.carrier) }
        guard !mine.isEmpty else { return await savePhoneCarrierReportingFirst(id: id, text: text) }
        let claims = Set(mine.map(\.carrier))
        phoneMediaClaimed.formUnion(claims)
        defer { phoneMediaClaimed.subtract(claims) }
        let images = mine.flatMap(\.images)
        let documents = mine.flatMap(\.documents)
        let message = Message(
            id: carrier, role: .user, content: text, timestamp: phoneCarrierStamp(),
            imageFileNames: images.map(\.name), documentFileNames: documents.map(\.name),
            imageFileSizes: images.map(\.size), documentFileSizes: documents.map(\.size),
            originChannel: PhoneLinkService.address)
        let accepted = await acceptPhoneMessage(message)
        if case .saved = accepted.outcome {
            // The text holds them now. (A failure here leaves them in the
            // list; the window's pass then sees that a message holds them.)
            if let now = readPhoneMedia() { _ = writePhoneMedia(now.filter { !claims.contains($0.carrier) }) }
        }
        return accepted
    }

    // MARK: The window

    /// Files that waited longer than the window become messages of their
    /// own (their carrier id is the message id, so a second pass, or a
    /// resend, finds the message and adds nothing). A file a stored message
    /// already holds (its text took it and the list could not be written)
    /// just leaves the list.
    func phoneFilesTick() async {
        guard !admissionPaused, !isRestoringMind, phoneIntakeIsOpen, let list = readPhoneMedia(), !list.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        let held = Set((messages + pendingMidTurnMessages).flatMap { $0.imageFileNames + $0.documentFileNames })
        var done: Set<String> = []
        for entry in list where !phoneMediaClaimed.contains(entry.carrier) {
            let names = (entry.images + entry.documents).map(\.name)
            if !names.isEmpty, names.allSatisfy(held.contains) {
                done.insert(entry.carrier)
                continue
            }
            guard now - entry.at >= Self.phoneMediaWindowSeconds, let carrier = UUID(uuidString: entry.carrier) else { continue }
            phoneMediaClaimed.insert(entry.carrier)
            let message = Message(
                id: carrier, role: .user, content: "", timestamp: phoneCarrierStamp(),
                imageFileNames: entry.images.map(\.name), documentFileNames: entry.documents.map(\.name),
                imageFileSizes: entry.images.map(\.size), documentFileSizes: entry.documents.map(\.size),
                originChannel: PhoneLinkService.address)
            let accepted = await acceptPhoneMessage(message)
            phoneMediaClaimed.remove(entry.carrier)
            if case .saved = accepted.outcome { done.insert(entry.carrier) }
        }
        guard !done.isEmpty, let now2 = readPhoneMedia() else { return }
        _ = writePhoneMedia(now2.filter { !done.contains($0.carrier) })
    }

    /// `/deleteuserdata` and a Mind import: the waiting files go (their
    /// bytes were in the folders that are deleted or replaced; their
    /// receipts are settled `buffered`, so nothing asks for them again).
    /// Nil when done (or nothing was there), else what could not be done.
    func discardPhoneMediaAfterReplacement() -> String? {
        phoneMediaClaimed.removeAll()
        if Self.phoneMediaDiscardFaultForTesting { return "phone app: the list of files waiting for their text could not be deleted" }
        if unlink(phoneMediaURL.path) != 0, errno != ENOENT { return "phone app: the list of files waiting for their text could not be deleted" }
        return nil
    }

    /// (Selftests only.) The deletion of the waiting list fails and the
    /// list stays as it was, readable (Codex S10 round 1, R2).
    nonisolated(unsafe) static var phoneMediaDiscardFaultForTesting = false

    /// Whether a file of a phone waits for its text (the carrier lookup of
    /// plan §4.7 item 11): found, absent, or not known.
    func lookupPhoneMedia(_ carrier: String) -> LookupResult? {
        guard let list = readPhoneMedia() else { return .unreadable }
        return list.contains(where: { $0.carrier == carrier }) ? .found(.buffered) : nil
    }
}
