import BrigliaLink
import Foundation

// MARK: - Delivery supervision (experimental phone channel, stage S11)
//
// What the assistant gives the phone link's supervisor: whether a text is a
// reply to a phone (it never falls back), the hand-over of a fallback to
// Telegram's own send path, and the relay list's surface for
// `briglia phone relays`, the menu and `doctor`. Everything here is reached
// only through a phone link, which exists only with the switch on.

extension ConversationManager {
    /// Whether a turn's texts for the app chat answer a phone's message:
    /// the message that started it, or one that joined it while it ran
    /// (`turnPhoneQuestions`), or a record that could not be read (then it
    /// may). Such a text is a reply: it never falls back to Telegram.
    func turnAnswersPhone(run: UUID, trigger: Message?) -> Bool {
        if let trigger, Self.isPhoneCarrier(trigger) { return true }
        return !(turnPhoneQuestions[run] ?? []).isEmpty || turnPhoneQuestionsUnknown.contains(run)
    }

    /// Telegram is paired and its channel runs.
    var phoneFallbackIsPossible: Bool {
        telegramAddress != nil && channels[.telegram] != nil
    }

    /// The supervisor recorded the attempt: the text goes to Telegram's
    /// own send path (its quick retries, then parking). Read now: a Telegram
    /// removed since the look is not sent to.
    func handPhoneFallback(_ text: String) {
        guard let telegram = telegramAddress, channels[.telegram] != nil else { return }
        phoneFallbacksHanded += 1
        print("[ConversationManager] Phone app: a message no phone picked up was handed to Telegram.")
        Task { [weak self] in try? await self?.sendText(text, to: telegram) }
    }

    /// The default relay set a new list starts from (and `reset` goes back
    /// to): the laboratory's, or the tested set of the release.
    var phoneDefaultRelays: [String] {
        Self.phoneDefaultRelays(forced: Self.phonePairingRelaysForTesting, lab: Self.phoneLabRelays())
    }

    /// The decision behind `phoneDefaultRelays`, kept apart so a check can
    /// run it with no laboratory and no selftest override.
    nonisolated static func phoneDefaultRelays(forced: [String]?, lab: [String]) -> [String] {
        if let forced { return forced }
        return lab.isEmpty ? phoneReleaseDefaultRelays : lab
    }

    /// The release's default relay set, by index into BrigliaLink's
    /// append-only table (`LinkRelays.known`, shared with the app): primal,
    /// snort, ditto, coinos. `LinkRelays.defaults` (the first four) still
    /// names nostr.oxtr.dev, which stopped answering (502, 2026-11-29); the
    /// table itself is not changed, so a pairing code reads `r=0,1,3,4`
    /// and the app decodes it with the table it has.
    nonisolated static let phoneReleaseDefaultRelayIndices = [0, 1, 3, 4]
    nonisolated static var phoneReleaseDefaultRelays: [String] {
        phoneReleaseDefaultRelayIndices.map { LinkRelays.known[$0] }
    }

    /// `relays` of the owner socket's `phone` request (`briglia phone
    /// relays`, the menu's "Use my own relay"): `list`, `add`, `remove`,
    /// `reset`.
    func phoneRelaysRemote(_ request: [String: Any]) -> [String: Any] {
        if let refusal = phoneOperationRefusal { return ["ok": false, "code": refusal.code, "message": refusal.text] }
        let verb = request["verb"] as? String ?? "list"
        let address = (request["address"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        guard verb != "list" else { return ["ok": true, "relays": phoneRelaysReport()] }
        guard let link = ensurePhoneLink() else {
            return ["ok": false, "code": "unavailable", "message": "The phone app is not available in this version yet."]
        }
        let change: PhoneLinkService.RelayChange
        switch verb {
        case "add": change = .add(address)
        case "remove": change = .remove(address)
        case "reset": change = .reset
        default: return ["ok": false, "message": "unknown relays action"]
        }
        switch link.changeRelays(change, defaults: phoneDefaultRelays) {
        case .success(let list):
            return ["ok": true, "message": "Relays: " + list.joined(separator: ", "), "relays": phoneRelaysReport()]
        case .failure(let why):
            let text: String
            let code: String
            switch why {
            case .stopped: (code, text) = ("unavailable", "The phone link is not running. Try again in a moment.")
            case .filesNotKnown: (code, text) = ("files", "The relay list cannot be read right now. Try again in a moment.")
            case .address: (code, text) = ("address", "That is not a relay address Briglia can use. Give a wss:// address, for example wss://relay.example.org")
            case .tooMany: (code, text) = ("too_many", "At most 8 relays. Remove one first.")
            case .empty: (code, text) = ("empty", "The list cannot be empty. Use reset for the default relays.")
            case .storage: (code, text) = ("storage", "Could not save to disk. Nothing was changed. Try again.")
            case .notKnown:
                (code, text) = ("relays_not_known", "The relay list could not be saved or read back, so it is not known yet whether the change took effect. What the paired phones need to find this computer is kept, and delivery resumes once the list can be read again. Check with briglia phone relays list in a moment.")
            }
            return ["ok": false, "code": code, "message": text, "relays": phoneRelaysReport()]
        }
    }

    /// The relay list as the surfaces show it: the list, whether it is the
    /// user's own, the addresses kept for phones that were told them, an
    /// announcement waiting for the phones, and each relay's health as the
    /// running relay set last said (connected, last accepted publish).
    func phoneRelaysReport() -> [String: Any] {
        guard let link = phoneLink else {
            return ["list": phoneDefaultRelays, "custom": false, "known": true, "kept": [String](), "health": [[String: Any]]()]
        }
        let state = link.delivery.relayState
        var out: [String: Any] = [
            "known": link.relayList != nil && state != nil,
            "custom": state?.custom ?? false,
            "pending": state?.announcement != nil,
            "kept": (state?.kept ?? []).map { $0.address + " (" + $0.reason + ")" },
        ]
        if let list = link.relayList { out["list"] = list.isEmpty ? phoneDefaultRelays : list }
        out["health"] = link.relayHealth.map { health -> [String: Any] in
            var entry: [String: Any] = ["address": health.address, "up": health.up]
            if let last = health.lastAccepted { entry["last_ok"] = last / 1000 }
            return entry
        }
        return out
    }

    /// Stage S11 for `doctor`: the fallback, the pings, the push endpoint.
    func phoneDeliveryDoctorReport(_ link: PhoneLinkService) -> [String: Any] {
        let counts = link.delivery.counts
        var out: [String: Any] = [
            "records": link.delivery.records?.count ?? -1,
            "registrations": link.delivery.push?.count ?? -1,
            "relay_state": link.delivery.relayState == nil ? "unreadable" : "ok",
            "push_endpoint": link.pushEndpointText ?? "none",
            "fallback": PhoneDelivery.fallbackToTelegram ? "on, \(PhoneDelivery.fallbackSeconds / 60) minutes" : "off",
            "supervised": counts.supervised, "picked_up": counts.pickedUp, "handed": counts.handed, "not_handed": counts.notHanded,
            "unsupervised": counts.unsupervised, "expired": counts.expired, "early": counts.early,
            "pings": counts.pings, "ping_failures": counts.pingFailures, "pings_no_token": counts.pingsNoToken,
            "pings_no_endpoint": counts.pingsNoEndpoint, "registrations_unpingable": counts.registrationsUnpingable,
        ]
        if let ok = link.delivery.lastPingOK { out["last_ping_ok"] = ok }
        return out
    }
}
