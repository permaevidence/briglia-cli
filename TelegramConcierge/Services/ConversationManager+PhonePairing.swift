import BrigliaLink
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// MARK: - Pairing, the phones and their removal (experimental phone channel, stage S6)
//
// Everything here is behind `BRIGLIA_EXPERIMENTAL_PHONE=1`. Pairing starts
// only on the computer (the menu page, `briglia phone pair`): there is no
// pairing command in any chat. The running assistant owns the phone link;
// the menu page it serves calls in here directly, and `briglia phone …`
// reaches it over the owner socket (`phoneRemote`). When no assistant runs
// nothing can be paired: the handshake needs its relay connections.
//
// One preference is read here with the switch on or off, and only when a
// message of a phone is loaded: `phone_carriers_released_through`, the
// moment of the last "reset phone link" (see `isProtectedPhoneCarrier`).

extension ConversationManager {
    /// A paired phone as the surfaces show it.
    struct PhoneEntry: Equatable {
        /// The short id of its key (eight hex digits): what `/unpair` and
        /// the menu name it by, since two phones can have the same name.
        let id: String
        let key: LinkPublicKey
        let name: String
        let pairedAt: Int64
        /// (0.2.80) The stable, opaque pairing id a program removes a phone
        /// by (`pairingID`): unlike the short id, no two pairings share it,
        /// not even the same key paired again.
        var pairing: String = ""

        static func == (one: PhoneEntry, other: PhoneEntry) -> Bool { one.id == other.id && one.key.hex == other.key.hex }
    }

    /// Why a surface was told no, in words for the owner.
    struct PhoneSurfaceRefusal: Error {
        /// A short word a page can translate (`busy`, `files`, …).
        var code = "refused"
        let text: String
    }

    /// What a surface is told about a removal or a reset.
    struct PhoneAnswer {
        let ok: Bool
        let code: String
        let message: String
    }

    /// A pairing code for the menu page or the terminal.
    struct PhonePairingCode {
        /// The text of the QR code (`briglia://pair?...`).
        let payload: String
        /// When the code stops working (seconds since 1970).
        let expiresAt: Int64
        let qr: QRCode.Matrix?
        /// The number of this offer in the running assistant: the surface
        /// that shows the code compares it with the open offer's (another
        /// surface may have made a newer code, which ended this one).
        var serial = 0
    }

    /// Selftests only: the batteries of the earlier stages compare exactly
    /// what each channel was handed, and turn the pairing, removal and
    /// reset notices off.
    nonisolated(unsafe) static var phoneSecurityNoticesMutedForTesting = false

    /// Selftests only: the relay addresses a pairing code names instead of
    /// the default set.
    nonisolated(unsafe) static var phonePairingRelaysForTesting: [String]?

    /// A laboratory on this machine (`BRIGLIA_PHONE_LAB_RELAYS`, a comma
    /// separated list of `ws://127.0.0.1:port` addresses; read only with
    /// the environment's explicit `BRIGLIA_EXPERIMENTAL_PHONE=1`: a lab
    /// override never applies because of the default). The addresses are dialled through the
    /// loopback seam of `RelayEndpoint`, which cannot leave this machine,
    /// and a pairing code names them instead of the public default set.
    /// This is how a phone app in a simulator first meets a real assistant.
    nonisolated static func phoneLabRelays(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        guard PhoneExperiment.forcedOn(environment), let raw = environment["BRIGLIA_PHONE_LAB_RELAYS"] else { return [] }
        return raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { (try? RelayEndpoint(loopback: $0)) != nil }
    }

    /// How the production phone link is configured: `wss://` with the
    /// system trust store, and, in a laboratory only, the loopback seam
    /// for exactly the addresses the laboratory named.
    nonisolated static func phoneLinkProductionConfiguration() -> PhoneLinkService.Configuration {
        var configuration = PhoneLinkService.Configuration()
        configuration.production = true
        let lab = phoneLabRelays()
        guard !lab.isEmpty else {
            // (Stage S10) The file hosts: production only. A lab (loopback
            // relays) keeps the default of no host at all.
            configuration.blobEndpoint = { try? BlobEndpoint(url: $0) }
            configuration.blobHosts = nil
            // (Stage S11) The push endpoint: production only (none until
            // the Worker exists).
            // (Phone polish §2) The release's Worker, or the owner's own
            // setting on this computer, revalidated here.
            let push = PhoneDelivery.pushChoice(in: StoragePaths.dataRoot)
            configuration.pushEndpoint = push.endpoint
            configuration.pushSource = push.label
            return configuration
        }
        let canonical = Set(lab.compactMap { try? RelayEndpoint(loopback: $0).text })
        configuration.endpoint = { address in
            if let endpoint = try? RelayEndpoint(address: address) { return endpoint }
            guard let endpoint = try? RelayEndpoint(loopback: address), canonical.contains(endpoint.text) else { return nil }
            return endpoint
        }
        return configuration
    }

    /// The relay addresses a new pairing code names when no phone is
    /// paired yet (with one paired, the saved addresses: the host decides).
    private var phonePairingDefaultRelays: [String] { phoneDefaultRelays }

    // MARK: Names

    /// A phone's own name as a surface may show it: what the phone sent in
    /// its pairing request, without control characters or line breaks, at
    /// most 48 characters. It is shown to the owner only (a chat reply, the
    /// menu page, the terminal) and never put into a prompt.
    nonisolated static func phoneDisplayName(_ raw: String) -> String {
        // Out: every control character (C0, DEL and C1: an 8-bit CSI would
        // be obeyed by a terminal that prints the name), every format
        // character (the bidirectional overrides and isolates, zero-width
        // marks), the line and paragraph separators, private-use and
        // unassigned scalars, and whatever else is default-ignorable.
        let cleaned = String(raw.unicodeScalars.filter { scalar in
            if scalar.properties.isDefaultIgnorableCodePoint { return false }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: return false
            default: return true
            }
        }.map { Character($0) })
            .trimmingCharacters(in: .whitespaces)
        let short = String(cleaned.prefix(48))
        return short.isEmpty ? "phone" : short
    }

    /// The first 32 hex characters of the SHA-256 of
    /// `briglia-phone-pairing-v1 NUL <assistant key hex> NUL <phone key hex>
    /// NUL <pairing generation> NUL <pairing time> NUL <reset epoch>`: public
    /// values only. The assistant key changes with a reset (which restarts
    /// the generation sequence); the generation changes when the same phone
    /// key is paired again; the pairing time and the reset epoch
    /// (`PhoneLinkEpoch`, written before a reset changes anything) tell
    /// apart a pairing made after a reset that was interrupted before the
    /// key went.
    nonisolated static func pairingID(assistant: String, phone: LinkPublicKey, generation: Int64, pairedAt: Int64, resetEpoch: String) -> String {
        let encoded = ["briglia-phone-pairing-v1", assistant.lowercased(), phone.hex.lowercased(), String(generation), String(pairedAt), resetEpoch]
            .joined(separator: "\u{0}")
        return String(SHA256.hash(data: Data(encoded.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32))
    }

    nonisolated static func validPairingID(_ value: String) -> Bool {
        value.count == 32 && value.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// The phone link's data folder (the profile's when there is no link).
    var phoneLinkDirectory: URL { phoneLink?.dataDirectory ?? StoragePaths.dataRoot }

    /// `epoch`: the reset epoch the pairing id is computed with (read now
    /// when nil).
    private func phoneEntry(_ device: LinkDevice, epoch: String? = nil) -> PhoneEntry {
        PhoneEntry(id: LinkEnvelope.shortID(of: device.key), key: device.key, name: Self.phoneDisplayName(device.name), pairedAt: device.pairedAt,
                   pairing: Self.pairingID(assistant: phoneLink?.assistantPublicKeyHex ?? "", phone: device.key, generation: device.pairingGeneration,
                                           pairedAt: device.pairedAt, resetEpoch: epoch ?? PhoneLinkEpoch.read(directory: phoneLinkDirectory)))
    }

    /// The phones paired now; nil when it is not known (no phone link, or
    /// its files are not known right now).
    /// Selftests only: the paired phones in place of the link's (0.2.80,
    /// pairing ids that collide in their short id or repeat a key).
    static var phoneEntriesForTesting: (() -> [PhoneEntry]?)?

    /// Every pairing id is computed with one reading of the reset epoch:
    /// `epoch`, or one read here.
    func pairedPhoneEntries(epoch: String? = nil) -> [PhoneEntry]? {
        if let seam = Self.phoneEntriesForTesting { return seam() }
        guard let phoneLink else { return PhoneExperiment.isEnabled() ? [] : nil }
        // (No phone key: nothing was ever paired, or a reset removed it.)
        if phoneLink.snapshot().pause == .noKey { return [] }
        let epoch = epoch ?? PhoneLinkEpoch.read(directory: phoneLinkDirectory)
        return phoneLink.pairedPhones()?.map { phoneEntry($0, epoch: epoch) }
    }

    /// Which phone a word names: its short id, or its name when exactly
    /// one phone has it (compared without case). `byPairing` (0.2.80, a
    /// program's removal: `unpair_checked`, or `unpair` with `pairing`): the
    /// word is a pairing id, matched exactly; none is `gone`. A short id or a
    /// name is never tried there, so a phone that went is never replaced by
    /// another one with the same short id.
    /// `epoch`: the operation's one reading of the reset epoch (read here
    /// when nil); every id compared is computed with it.
    func resolvePhone(_ word: String, byPairing: Bool = false, epoch given: String? = nil) -> Result<PhoneEntry, PhoneSurfaceRefusal> {
        let epoch = given ?? PhoneLinkEpoch.read(directory: phoneLinkDirectory)
        // (0.2.80) No removal by pairing id while the reset epoch cannot be
        // read: an id computed without it cannot tell two incarnations of a
        // pairing apart.
        if byPairing, epoch == PhoneLinkEpoch.unreadableMarker {
            return .failure(words(for: .filesNotKnown))
        }
        guard let phones = pairedPhoneEntries(epoch: epoch) else {
            return .failure(words(for: .filesNotKnown))
        }
        let wanted = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return .failure(PhoneSurfaceRefusal(code: "which", text: "Say which phone: its name or its id (see /phones).")) }
        if byPairing {
            // Exactly one (a pairing id is unique; anything else is refused).
            let matches = phones.filter { $0.pairing == wanted }
            guard matches.count == 1 else {
                return .failure(PhoneSurfaceRefusal(code: "gone", text: "That phone is not paired any more."))
            }
            return .success(matches[0])
        }
        if let byID = phones.first(where: { $0.id == wanted.lowercased() }) { return .success(byID) }
        let byName = phones.filter { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
        if byName.count == 1 { return .success(byName[0]) }
        if byName.count > 1 {
            return .failure(PhoneSurfaceRefusal(code: "which", text: "More than one phone is called “\(wanted)”. Use its id: " + byName.map(\.id).joined(separator: ", ") + "."))
        }
        return .failure(PhoneSurfaceRefusal(
            code: "gone", text: phones.isEmpty ? "No phone is paired." : "No paired phone is called “\(wanted)”. See /phones."))
    }

    // MARK: Admission

    /// Why a pairing, a removal or a reset cannot be done now, or nil. The
    /// same things that hold a settings change of the menu off: the
    /// assistant's memory is being replaced, or an update has paused it.
    var phoneOperationRefusal: PhoneSurfaceRefusal? {
        guard PhoneExperiment.isEnabled() else {
            return PhoneSurfaceRefusal(code: "unavailable", text: Self.phoneAppOffText)
        }
        if isRestoringMind {
            return PhoneSurfaceRefusal(code: "restoring", text: "Briglia is replacing its memory right now. Try again in a moment.")
        }
        if admissionPaused { return PhoneSurfaceRefusal(code: "updating", text: Self.updatingRefusal) }
        if mainIdentityRequest != nil { return words(for: .busy) }
        return nil
    }

    /// (0.2.80) The refusal of an offer that would make a new phone key
    /// over orphaned pairings (code `files`); the menu recognises it by
    /// this text (it always talks to its own process).
    nonisolated static let phoneOrphanedFilesText = "The phone link's files belong to a phone key that is missing, so a new pairing cannot use them. Reset the phone link (briglia menu, Phone app), then pair the phones again."

    private func words(for refusal: PhoneLinkRefusal) -> PhoneSurfaceRefusal {
        switch refusal {
        case .stopped: return PhoneSurfaceRefusal(code: "stopped", text: "The phone link is not running.")
        case .filesNotKnown:
            return PhoneSurfaceRefusal(
                code: "files",
                text: "The phone link's files cannot be read right now. Try again in a moment. If it stays like this, reset the phone link (briglia menu, Phone app) and pair the phones again.")
        case .orphanedFiles:
            return PhoneSurfaceRefusal(code: "files", text: Self.phoneOrphanedFilesText)
        case .storage: return PhoneSurfaceRefusal(code: "storage", text: "Could not save to disk. Nothing was changed. Try again.")
        case .relays: return PhoneSurfaceRefusal(code: "relays", text: "The relay addresses cannot be used.")
        case .offer:
            return PhoneSurfaceRefusal(code: "offer", text: "The pairing code could not be made (the assistant's name is too long for it).")
        case .busy:
            return PhoneSurfaceRefusal(code: "busy", text: "A message from the phone is being taken in right now. Try again in a moment.")
        case .link(.tooManyDevices):
            return PhoneSurfaceRefusal(
                code: "too_many", text: "No more phones can be paired (\(AssistantLink.maximumDevices) at most). Remove one first.")
        case .link(.unknownDevice): return PhoneSurfaceRefusal(code: "gone", text: "That phone is not paired any more.")
        case .link, .address, .notInThisStage, .noPhone: return PhoneSurfaceRefusal(text: "The phone link refused. Try again.")
        }
    }

    // MARK: Pairing

    /// A new pairing code (ten minutes, one use). A former code stops
    /// working. The phone link is created here on first use.
    func phonePairingCode() -> Result<PhonePairingCode, PhoneSurfaceRefusal> {
        if let refusal = phoneOperationRefusal { return .failure(refusal) }
        guard let link = ensurePhoneLink() else {
            return .failure(PhoneSurfaceRefusal(code: "unavailable", text: Self.phoneAppOffText))
        }
        switch link.pairingOffer(name: AssistantName.current(), defaultRelays: phonePairingDefaultRelays) {
        case .failure(.storage):
            // No new code was made, which is not "nothing changed": the
            // save that reported the failure may have ended a code that
            // was open (and a first code may have left a key behind).
            return .failure(PhoneSurfaceRefusal(
                code: "code_storage",
                text: "Could not save to disk, so no new code was made. A code that was showing before may have stopped working. Try again."))
        case .failure(let refusal):
            return .failure(words(for: refusal))
        case .success(let payload):
            guard let offer = try? PairingOffer(payload: payload) else { return .failure(words(for: .offer)) }
            return .success(PhonePairingCode(
                payload: payload, expiresAt: offer.expiresAt, qr: QRCode.encode(payload), serial: link.openOfferSerial))
        }
    }

    /// A surface ends the code it shows (its own Cancel): the code stops
    /// working. `serial`: only that offer (not a newer one of another
    /// surface). Nothing calls this when a menu page is closed, its link
    /// is replaced, the menu shuts down or `briglia phone pair` is
    /// interrupted: such a code stays good until it is used, replaced by a
    /// newer one, or ten minutes old.
    func cancelPhonePairing(serial: Int? = nil) {
        guard PhoneExperiment.isEnabled() else { return }
        phoneLink?.cancelPairingOffer(serial: serial)
    }

    /// A pairing completes only while the assistant takes work in: not
    /// while its memory is being replaced (`/deleteuserdata`, a Mind
    /// import), not while an update has paused admission. The same two
    /// things that refuse a code, a removal and a reset
    /// (`phoneOperationRefusal`) and a phone's text (`savePhoneCarrier`).
    var phonePairingIsAdmitted: Bool { !admissionPaused && !isRestoringMind }

    /// A phone was paired just now. Pairing counts as use of the app chat
    /// (plan §3.4, stage S5b). And the owner is told wherever else he can
    /// be reached (plan §5.1, a stated exception to the latest-channel
    /// rule: the notice is about the app chat, so it does not go only
    /// there): Telegram if it is paired, the phones that were paired
    /// before, and the terminal. The text names the phone by the name the
    /// phone gave and by its id, and says how to remove it. It is a
    /// notice: not saved in history, never part of a prompt.
    func phoneWasPaired(_ device: LinkDevice) {
        noteUserActivity(on: PhoneLinkService.address)
        let entry = phoneEntry(device)
        let text = Self.phonePairedNotice(entry)
        print("[ConversationManager] Phone app: paired “\(entry.name)” (\(entry.id)).")
        guard !Self.phoneSecurityNoticesMutedForTesting else { return }
        phoneLink?.notifyPhones(text, except: device.key)
        guard let telegram = telegramAddress else { return }
        phoneSecurityNotices += 1
        Task { [weak self] in try? await self?.sendText(text, to: telegram) }
    }

    nonisolated static func phonePairedNotice(_ entry: PhoneEntry) -> String {
        "📱 A phone was paired with the Briglia app just now: “\(entry.name)” (id \(entry.id)). If this was not you, send /unpair \(entry.id) erase"
    }

    /// What the owner is told about "Remove and erase". It is an order
    /// the phone gets when it is next heard, not a fact: nothing tells the
    /// computer that a phone has erased its chat. The order is given for
    /// 30 days from the removal (`AssistantLink.retentionSeconds`), and a
    /// reset of the phone link ends it. The words promise no more.
    nonisolated static let phoneEraseOrderWords =
        "When that phone is next online, Briglia tells it to erase its chat. Briglia keeps trying for 30 days, unless the phone link is reset."

    nonisolated static func phoneRemovedNotice(_ entry: PhoneEntry, erase: Bool) -> String {
        "📱 The phone “\(entry.name)” (id \(entry.id)) was removed from the Briglia app."
            + (erase ? " " + phoneEraseOrderWords : "")
    }

    // MARK: Removal

    /// Removes a phone. `erase`: the phone is also told to erase its chat
    /// of this assistant when it next comes online ("Remove and erase",
    /// for a lost phone), for 30 days from now and until a reset of the
    /// phone link. Without it the chat stays readable on the phone.
    /// `tellTelegram`: false when the removal was asked for on Telegram
    /// (its reply says it).
    ///
    /// `keepAWay` (0.2.80): refused `last_way` when removing this phone would
    /// leave no way to talk to Briglia (the Mac app starter's rule,
    /// `ReachRule`): decided on this owner's own phone list and stored
    /// settings in the same main-actor section as the removal, so neither
    /// can change in between. `byPairing`: see `resolvePhone`.
    func removePhone(_ word: String, erase: Bool, tellTelegram: Bool = true, keepAWay: Bool = false, byPairing: Bool = false) -> PhoneAnswer {
        if let refusal = phoneOperationRefusal { return PhoneAnswer(ok: false, code: refusal.code, message: refusal.text) }
        guard let link = phoneLink else { return PhoneAnswer(ok: false, code: "gone", message: "No phone is paired.") }
        // One reading of the reset epoch for the whole removal: the match
        // and the remaining-way check use ids computed with it.
        let epoch = PhoneLinkEpoch.read(directory: link.dataDirectory)
        let entry: PhoneEntry
        switch resolvePhone(word, byPairing: byPairing, epoch: epoch) {
        case .failure(let why): return PhoneAnswer(ok: false, code: why.code, message: why.text)
        case .success(let found): entry = found
        }
        if keepAWay, let refusal = lastWayRefusal(removing: entry, link: link, epoch: epoch) {
            return PhoneAnswer(ok: false, code: "last_way", message: refusal)
        }
        switch link.unpair(entry.key, erase: erase) {
        case .taken:
            let notice = Self.phoneRemovedNotice(entry, erase: erase)
            print("[ConversationManager] Phone app: removed “\(entry.name)” (\(entry.id))\(erase ? ", erase asked" : "").")
            if !Self.phoneSecurityNoticesMutedForTesting { link.notifyPhones(notice, except: entry.key) }
            if tellTelegram, !Self.phoneSecurityNoticesMutedForTesting, let telegram = telegramAddress {
                phoneSecurityNotices += 1
                Task { [weak self] in try? await self?.sendText(notice, to: telegram) }
            }
            return PhoneAnswer(ok: true, code: erase ? "removed_erase" : "removed", message: erase
                ? "Removed “\(entry.name)”. " + Self.phoneEraseOrderWords
                : "Removed “\(entry.name)”. The chat stays readable on that phone.")
        case .refused(let refusal):
            let why = words(for: refusal)
            return PhoneAnswer(ok: false, code: why.code, message: why.text)
        case .unknown:
            return PhoneAnswer(
                ok: false, code: "unknown_outcome",
                message: "Could not confirm the removal (the disk reported a failure). Look at the list again in a moment.")
        }
    }

    /// (0.2.80, `keep_a_way`) Why removing `entry` would leave no way to
    /// talk to Briglia, or nil when one remains. Synchronous, on the same
    /// main-actor section as the removal. Unreadable facts never count: the
    /// settings (never the default-on switch), the phone files, the record.
    /// With Telegram absent another phone must count: the saved switch on,
    /// a usable saved relay address, the saved key the running service's
    /// (decoded exactly), and, by C.0, a phone of the running list other
    /// than this one that a restart would recover from the saved files and
    /// that the writer confirmed for that key, matched by pairing id.
    private func lastWayRefusal(removing entry: PhoneEntry, link: PhoneLinkService, epoch: String) -> String? {
        guard epoch != PhoneLinkEpoch.unreadableMarker, let phones = pairedPhoneEntries(epoch: epoch) else { return ReachRule.phoneWayNotKnownMessage }
        guard case .value(let stored) = HostStoredState.settings() else { return ReachRule.phoneWayNotKnownMessage }
        if HostStoredState.telegramConfigured(stored) { return nil }
        let others = phones.filter { $0.key != entry.key }
        guard !others.isEmpty, ReachRule.phoneSwitchSaved(stored) else { return ReachRule.phoneLastWayMessage }
        switch link.savedRelayUsable() {
        case true?: break
        case false?: return ReachRule.phoneLastWayMessage
        case nil: return ReachRule.phoneWayNotKnownMessage
        }
        guard let savedHex = stored[KeychainHelper.phoneLinkKeyKey], let saved = try? LinkSecretKey(hex: savedHex),
              let running = link.assistantPublicKeyHex, saved.publicKey.hex == running else { return ReachRule.phoneWayNotKnownMessage }
        guard let relays = link.relayList,
              let countable = PhoneLinkRecovery.countable(keyHex: savedHex, relays: relays, canonical: link.canonicalRelay,
                                                          directory: link.dataDirectory, epoch: epoch) else {
            return ReachRule.phoneWayNotKnownMessage
        }
        let recovered = others.filter { countable.recovered.contains($0.pairing) }
        guard !recovered.isEmpty else { return ReachRule.phoneNotRecoverableMessage }
        guard recovered.contains(where: { countable.confirmed.contains($0.pairing) }) else {
            // "Opening the app confirms it" only where a session still can.
            return recovered.contains(where: { countable.awaiting.contains($0.pairing) }) ? ReachRule.phoneNotConfirmedMessage : ReachRule.phoneNotRecoverableMessage
        }
        return nil
    }

    // MARK: Reset

    static let phoneCarriersReleasedKey = "phone_carriers_released_through"

    /// The moment of the last "reset phone link" that was taken: messages
    /// a phone sent up to then belong to pairings that no longer exist.
    var phoneCarriersReleasedThrough: Date? {
        let value = Prefs.store.double(forKey: Self.phoneCarriersReleasedKey)
        return value > 0 ? Date(timeIntervalSince1970: value) : nil
    }

    /// Whether the rule for "no phone link to ask" still holds a message
    /// of a phone in the stores (the owner's decision of 2026-11-15, see
    /// `phoneNoAuthorityRefusal`). It does unless a reset of the phone
    /// link was taken after the message was stored: the reset removed
    /// every pairing and the assistant's key, so no phone can send that
    /// message again, which was the only reason to keep it. A message
    /// stored after the reset is never older than it (`savePhoneCarrier`
    /// stamps it later than the reset, whatever the clock says).
    func isProtectedPhoneCarrier(_ message: Message) -> Bool {
        guard Self.isPhoneCarrier(message) else { return false }
        guard let released = phoneCarriersReleasedThrough else { return true }
        return message.timestamp > released
    }

    /// "Reset phone link" (plan §5.4): every pairing and the assistant's
    /// phone key go; the next pairing makes a new key, so every phone
    /// sees another assistant and starts an empty chat. It also retires an
    /// earlier experiment: the messages phones sent before it are released
    /// from the rule that kept them in the stores while there was no phone
    /// link to ask (the mark is written last, after the link's reset is on
    /// disk: with the mark and an old pairing both there, an old phone's
    /// resend could find its message archived and be taken twice).
    func resetPhoneLink(withComputer: Bool = false) -> PhoneAnswer {
        if let refusal = phoneOperationRefusal { return PhoneAnswer(ok: false, code: refusal.code, message: refusal.text) }
        // (Phone polish Part B, Codex R4) the reset moves the released-carrier
        // mark in the preferences: not while the setup → full switch runs.
        guard beginSwitchSensitive() else { return PhoneAnswer(ok: false, code: "starting", message: Self.startingRefusal) }
        defer { endSwitchSensitive() }
        guard let link = ensurePhoneLink() else {
            return PhoneAnswer(ok: false, code: "unavailable", message: Self.phoneAppOffText)
        }
        // (0.2.80) The link's own refusals first, before anything is
        // written; then a new reset epoch, part of every pairing id, so even
        // a reset interrupted after the pairing files went (the same
        // assistant key, the generation sequence restarted) never lets a
        // later pairing repeat an earlier one's id. Not written: refused,
        // nothing changed. Written but not confirmed durable: the reset
        // stops before anything is removed (the ids have changed already).
        if let refusal = link.resetRefusal() {
            let why = words(for: refusal)
            return PhoneAnswer(ok: false, code: why.code, message: why.text)
        }
        if AssistantProfile.isDefault { PhoneMainMembership.live.remindOthers() }
        switch PhoneLinkEpoch.writeFresh(directory: link.dataDirectory) {
        case .written: break
        case .notWritten:
            let why = words(for: .storage)
            return PhoneAnswer(ok: false, code: why.code, message: why.text)
        case .notDurable:
            return PhoneAnswer(ok: false, code: "unknown_outcome", message: "The reset did not finish (the disk reported a failure). Run it again.")
        }
        // The other assistants see the new epoch and do the same reset
        // (`PhoneExtraMembership.pendingReset`).
        let everywhere = AssistantProfile.isDefault ? " for all assistants on this computer" : ""
        switch link.reset() {
        case .taken:
            if AssistantProfile.isDefault { PhoneMainMembership.live.forgetUnreadable() }
            // Not earlier than any message of a phone that is loaded: a
            // clock that went back must not leave one protected for ever.
            let newest = (messages + pendingMidTurnMessages).filter(Self.isPhoneCarrier).map(\.timestamp).max()
            let mark = max(Date(), newest ?? .distantPast)
            Prefs.store.set(mark.timeIntervalSince1970, forKey: Self.phoneCarriersReleasedKey)
            print("[ConversationManager] Phone app: the phone link was reset.")
            // (The first assistant already said it for all of them.)
            if !withComputer, !Self.phoneSecurityNoticesMutedForTesting, let telegram = telegramAddress {
                phoneSecurityNotices += 1
                Task { [weak self] in
                    try? await self?.sendText("📱 The Briglia app's phone link was reset\(everywhere): every phone was removed.", to: telegram)
                }
            }
            return PhoneAnswer(ok: true, code: "reset", message: "The phone link was reset\(everywhere). Every phone was removed; pair them again to use the app.")
        case .refused(let refusal):
            let why = words(for: refusal)
            return PhoneAnswer(ok: false, code: why.code, message: why.text)
        case .unknown:
            return PhoneAnswer(ok: false, code: "unknown_outcome", message: "The reset did not finish (the disk reported a failure). Run it again.")
        }
    }

    func resetWithComputer(_ link: PhoneLinkService) -> Bool {
        // (The first assistant finishes its own, and then says so.)
        resetPhoneLink(withComputer: AssistantProfile.isExtra).ok
    }

    /// After a reset the phone link has no key and nothing to do. For what
    /// this computer does by itself it goes too, as after a restart: the
    /// next pairing makes it again.
    func dropPhoneLinkWithoutKey() async {
        if phoneLink?.hasNoKey == true { await stopPhoneLink() }
    }

    // MARK: Chat commands (/phones, /unpair): listed and handled only with the switch on

    static let phoneCommandLines = [
        "Phone app:",
        "/phones — The phones paired with the Briglia app",
        "/unpair — Remove a phone (name or id; add “erase” to also tell it to erase its chat when it is next online)",
    ].joined(separator: "\n")

    func phonesListText() -> String {
        guard let phones = pairedPhoneEntries() else { return "The phone link's files cannot be read right now. Try again in a moment." }
        guard !phones.isEmpty else { return "No phone is paired with the Briglia app. Pair one from `briglia menu` on the computer." }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        var lines = ["Phones paired with the Briglia app:"]
        for phone in phones {
            lines.append("• \(phone.name) (id \(phone.id)), paired \(formatter.string(from: Date(timeIntervalSince1970: TimeInterval(phone.pairedAt))))")
        }
        lines.append("Remove one with /unpair <name or id>. Add “erase” to also tell that phone to erase its chat when it is next online (for a lost phone).")
        return lines.joined(separator: "\n")
    }

    func handlePhonesCommand() async {
        try? await sendText(phonesListText())
    }

    /// `/unpair <name or id> [erase]`.
    /// The option that asks a phone's `/unpair` to erase (stage S8): the
    /// app's "Remove and erase" (a lost phone) sends `/unpair --erase <name>`.
    static let phoneUnpairEraseOption = "--erase"

    func handleUnpairCommand(_ argument: String, fromTelegram: Bool, explicitErase: Bool? = nil) async {
        var parts = argument.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var erase = explicitErase ?? false
        // The whole argument first: a phone whose name ends in the word
        // keeps its name, and is removed without the erase. (From the
        // phone the erase is explicit: the name is taken as it is.)
        var wholeIsAPhone = false
        if case .success = resolvePhone(parts.joined(separator: " ")) { wholeIsAPhone = true }
        if explicitErase == nil, !wholeIsAPhone, let last = parts.last, ["erase", "cancella"].contains(last.lowercased()), parts.count > 1 {
            erase = true
            parts.removeLast()
        }
        let word = parts.joined(separator: " ")
        guard !word.isEmpty else {
            try? await sendText("Usage: /unpair <name or id> [erase]\n\n" + phonesListText())
            return
        }
        let result = removePhone(word, erase: erase, tellTelegram: !fromTelegram)
        try? await sendText(result.message)
    }

    // MARK: The surface for the menu page and `briglia phone …`

    /// The refusal of a phone action while the phone app is off in this
    /// process (PHONE_MENU_DEFAULT_ON_PLAN §3.2).
    nonisolated static var phoneAppOffText: String {
        PhoneAppSwitch.forced(ProcessInfo.processInfo.environment) == false
            ? "The phone app is switched off by \(PhoneExperiment.key)=0 in this Briglia's environment."
            : "The phone app is switched off. Switch it on in briglia menu (or: briglia phone on), then restart Briglia (/restart)."
    }

    /// The owner's switch state (PHONE_MENU_DEFAULT_ON_PLAN §3.5): what this
    /// process runs with, the saved choice, what a restart with the same
    /// environment would run with, and whether that differs. Answered on or
    /// off (the owner socket's `phone_switch`, the live menu). No secret.
    func phoneSwitchState() -> [String: Any] {
        PhoneAppSwitch.state()
    }

    /// `/status`'s phone-switch line: only when the app is off in this
    /// process or a saved change waits for a restart; nothing in the
    /// default state.
    func phoneSwitchStatusLines() -> [String] {
        let state = PhoneAppSwitch.state()
        let running = state["running"] as? [String: Any] ?? [:]
        let on = running["on"] as? Bool ?? true
        if state["pending"] as? Bool == true {
            return [(state["applies_on_restart"] as? Bool == true)
                ? "Phone app: switched on; takes effect when Briglia restarts (/restart)."
                : "Phone app: switched off; takes effect when Briglia restarts (/restart)."]
        }
        guard !on else { return [] }
        return [running["source"] as? String == PhoneAppSwitch.Source.environmentOff.rawValue
            ? "Phone app: off (\(PhoneExperiment.key)=0)."
            : "Phone app: off (briglia menu → Phone app)."]
    }

    /// What the phone card of the menu page and `briglia phone status`
    /// show. No secret is in it.
    func phoneStatus() -> [String: Any] {
        var out: [String: Any] = ["available": PhoneExperiment.isEnabled()]
        guard PhoneExperiment.isEnabled() else { return out }
        let snapshot = phoneLink?.snapshot()
        if let phones = pairedPhoneEntries() {
            out["phones"] = phones.map { ["id": $0.id, "name": $0.name, "paired_at": $0.pairedAt, "pairing": $0.pairing] as [String: Any] }
            out["known"] = true
        } else {
            out["phones"] = [[String: Any]]()
            out["known"] = false
        }
        out["pairing_open"] = snapshot?.pairingOpen ?? false
        out["pairing_serial"] = snapshot?.offerSerial ?? 0
        out["relays_up"] = snapshot?.relaysUp ?? 0
        out["erase_owed"] = snapshot?.erasuresOwed ?? 0
        if let refusal = phoneOperationRefusal { out["held"] = refusal.code }
        out["latest"] = lastUserChannelAddress?.kind == .phone
        // (Stage S11.) The relay list and each relay's health.
        out["relays"] = phoneRelaysReport()
        // (Stage S7.) What `doctor` prints: numbers and words only.
        out["doctor"] = phoneDoctorReport()
        return out
    }

    /// `unpair_checked` while the phone app is off in this process: marked,
    /// so a managing program can tell it from an older Briglia.
    nonisolated static func uncheckedPhoneOff() -> [String: Any] {
        ["ok": false, "code": "unavailable", "message": phoneAppOffText, "checked": true]
    }

    /// `unpair_checked` (fields strict: a present field of the wrong type is
    /// refused before anything is looked up).
    private func phoneRemoveChecked(_ request: [String: Any]) -> [String: Any] {
        func invalid(_ message: String) -> [String: Any] { ["ok": false, "code": "invalid_value", "message": message] }
        guard let pairing = request["pairing"] as? String, Self.validPairingID(pairing) else {
            return invalid("pairing must be the phone's pairing id (32 lowercase hex characters).")
        }
        var erase = false
        if let raw = request["erase"] {
            guard BashTools.isJSONBoolean(raw), let flag = raw as? Bool else { return invalid("erase must be true or false.") }
            erase = flag
        }
        var keepAWay = false
        if let raw = request["keep_a_way"] {
            guard BashTools.isJSONBoolean(raw), let flag = raw as? Bool else { return invalid("keep_a_way must be true or false.") }
            keepAWay = flag
        }
        let result = removePhone(pairing, erase: erase, keepAWay: keepAWay, byPairing: true)
        return ["ok": result.ok, "code": result.code, "message": result.message]
    }

    /// One request of the menu page or of `briglia phone …` (the owner
    /// socket's `phone` request): `status`, `pair`, `pair_cancel`,
    /// `unpair` (`phone`, `erase`), `reset`. Always answers `ok` and, for a
    /// refusal, a `message` in plain words.
    func phoneRemote(_ request: [String: Any]) -> [String: Any] {
        guard PhoneExperiment.isEnabled() else {
            if request["action"] as? String == "unpair_checked" { return Self.uncheckedPhoneOff() }
            return ["ok": false, "message": Self.phoneAppOffText]
        }
        switch request["action"] as? String ?? "" {
        case "status":
            return ["ok": true, "status": phoneStatus()]
        case "pair":
            switch phonePairingCode() {
            case .failure(let why):
                return ["ok": false, "code": why.code, "message": why.text, "status": phoneStatus()]
            case .success(let code):
                var out: [String: Any] = [
                    "ok": true, "payload": code.payload, "expires_at": code.expiresAt, "serial": code.serial, "status": phoneStatus(),
                ]
                if let qr = code.qr { out["qr"] = qr.rows }
                return out
            }
        case "pair_cancel":
            cancelPhonePairing(serial: (request["serial"] as? NSNumber)?.intValue)
            return ["ok": true, "status": phoneStatus()]
        case "unpair":
            // (0.2.80) Optional `pairing` (the menu, which always asks its
            // own process): exactly that phone. Without it, as before.
            // `keep_a_way` exists only on `unpair_checked`.
            if request["keep_a_way"] != nil {
                return ["ok": false, "code": "invalid_value", "message": "keep_a_way needs unpair_checked.", "status": phoneStatus()]
            }
            var word = request["phone"] as? String ?? ""
            var byPairing = false
            if let raw = request["pairing"] {
                guard let pairing = raw as? String, Self.validPairingID(pairing) else {
                    return ["ok": false, "code": "invalid_value", "message": "pairing must be the phone's pairing id.", "status": phoneStatus()]
                }
                word = pairing
                byPairing = true
            }
            let result = removePhone(word, erase: request["erase"] as? Bool ?? false, byPairing: byPairing)
            return ["ok": result.ok, "code": result.code, "message": result.message, "status": phoneStatus()]
        case "unpair_checked":
            // (0.2.80) A managing program's guarded removal: by id only, with
            // an optional `keep_a_way`. Its own action, so a Briglia from
            // before 0.2.80 answers "unknown phone action" without acting;
            // every answer here carries `checked: true`.
            var out = phoneRemoveChecked(request)
            out["checked"] = true
            out["status"] = phoneStatus()
            return out
        case "reset":
            let result = resetPhoneLink()
            return ["ok": result.ok, "code": result.code, "message": result.message, "status": phoneStatus()]
        case "relays":
            // (Stage S11) `briglia phone relays`, the menu's own relay.
            var out = phoneRelaysRemote(request)
            out["status"] = phoneStatus()
            return out
        default:
            return ["ok": false, "message": "unknown phone action"]
        }
    }
}
