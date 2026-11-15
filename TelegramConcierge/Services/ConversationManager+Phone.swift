import BrigliaLink
import Foundation
import NIOPosix

// MARK: - The phone channel inside the assistant (experimental, stage S5a)
//
// Everything here is behind `BRIGLIA_EXPERIMENTAL_PHONE=1`. With the switch
// off no phone link exists: nothing below reads a file, writes one, dials a
// relay or registers a channel, whatever an earlier experiment left on
// disk.
//
// What this stage does not do (later stages): the latest-channel rule (the
// phone never becomes `lastUserChannelAddress` here, so the app receives
// only replies to what was typed in it), pairing surfaces, the lifecycle
// commands, typed requests, files and voice.

extension ConversationManager: PhoneLinkCarriers {
    /// Selftests only: how the next phone link created in this process is
    /// configured (loopback endpoints, short timings).
    nonisolated(unsafe) static var phoneLinkConfigurationForTesting: PhoneLinkService.Configuration?
    nonisolated(unsafe) static var phoneLinkClockForTesting: PhoneLinkClock?

    /// At launch: with the switch on and a phone key in the secret store
    /// (or a secret store that cannot be read: "no key" is then not
    /// known), the phone link is created and recovered from its files.
    /// With no key nothing is created: nothing was ever paired here.
    func startPhoneLinkIfPaired() {
        guard PhoneExperiment.isEnabled() else { return }
        if case .absent = PhoneLinkKeyStore.secretStore.load() { return }
        ensurePhoneLink()
    }

    /// The phone link, created on first use (lazy start): at launch when a
    /// key exists, otherwise when a pairing is first asked for (stage S6's
    /// commands; the selftest). Nil with the switch off.
    @discardableResult
    func ensurePhoneLink() -> PhoneLinkService? {
        guard PhoneExperiment.isEnabled() else { return nil }
        if let phoneLink { return phoneLink }
        let service = PhoneLinkService(
            disk: PhoneLinkDisk(directory: appFolder), keys: .secretStore,
            loop: MultiThreadedEventLoopGroup.singleton.any(),
            clock: Self.phoneLinkClockForTesting ?? PhoneLinkClock(),
            configuration: Self.phoneLinkConfigurationForTesting ?? PhoneLinkService.Configuration(),
            carriers: self)
        phoneLink = service
        channels[.phone] = service
        service.start()
        return service
    }

    /// Ends the phone link of this process (a selftest's "the process
    /// ends"; stage S7's lifecycle later).
    func stopPhoneLink() async {
        guard let service = phoneLink else { return }
        phoneLink = nil
        channels.removeValue(forKey: .phone)
        await service.stop()
    }

    // MARK: The inbound core, for the phone

    /// The phone's transport callbacks do nothing: what Telegram does at
    /// those points (the durability flag, the notices, the 👀) the phone
    /// gets as the outcome in its acknowledgement.
    private var phoneInboundTransport: InboundTransport {
        InboundTransport(
            notDurablyAccepted: {},
            heldUntilHistoryLoads: { _ in },
            refusedHeldQueueUnreadable: {},
            queuedForRunningTurn: { _ in })
    }

    /// A phone's text enters the shared inbound core as an ordinary user
    /// message: its id is the item's carrier id (the same on every
    /// resend), its origin the app chat, and nothing starts before it is
    /// saved. It is never a command: `handleControlCommandIfNeeded` is not
    /// on this path.
    ///
    /// This path does not pass through the poll loop, which is what holds
    /// Telegram off while the assistant's memory is being replaced
    /// (`/deleteuserdata`, a Mind import, a settings change of the browser
    /// menu) or an update has paused admission; like the app composer it
    /// has those two guards of its own. A text that arrives then is not
    /// stored and starts nothing: the outcome is "not known" (the stores
    /// are being swapped), the phone is answered `unresolved`, and its
    /// resend is a lookup.
    func savePhoneCarrier(id: String, text: String) async -> CarrierOutcome {
        guard let carrier = UUID(uuidString: id) else { return .saved(.refused(code: "carrier")) }
        guard !admissionPaused, !isRestoringMind else { return .uncertain }
        let message = Message(id: carrier, role: .user, content: text, originChannel: PhoneLinkService.address)
        switch await acceptInbound(InboundItem(message: message, requireSavedCarrier: true), via: phoneInboundTransport) {
        case .startedTurn(saved: true):
            return .saved(.message)
        case .queuedForRunningTurn(saved: true):
            return .saved(.queued)
        case .heldUntilHistoryLoads:
            return .saved(.held)
        case .alreadyStored:
            // A store already holds it (a copy a restart loaded, or an
            // earlier acceptance whose outcome never reached the link).
            if pendingMidTurnMessages.contains(where: { $0.id == carrier }) {
                return .saved(historyLoadFailure != nil ? .held : .queued)
            }
            return .saved(.message)
        case .notSaved, .refused:
            return .notSaved
        case .saveUncertain:
            return .uncertain
        case .startedTurn(saved: false), .queuedForRunningTurn(saved: false):
            // Not reachable under the carrier rule; never reported as saved.
            return .uncertain
        }
    }

    /// Whether a carrier is in the stores (plan §4.7 item 11).
    ///
    /// Found: it is in memory in a store the next write keeps (the queue,
    /// or history that loaded). Absent: it is in no store in memory, and
    /// the history file and the queue file were both read and neither
    /// holds it. Anything else is not known: a store that cannot be read,
    /// and a copy that only a file holds while memory does not (the item
    /// an uncertain save took back out: the next write from memory drops
    /// it, a restart loads it). One exception: until this process has
    /// written or recovered the queue file, that file is ahead of memory,
    /// and a carrier in it counts as found.
    ///
    /// While the stores are being replaced nothing is inferred from them.
    func lookupPhoneCarrier(id: String) -> LookupResult {
        guard let carrier = UUID(uuidString: id) else { return .absent }
        guard !isRestoringMind else { return .unreadable }
        if pendingMidTurnMessages.contains(where: { $0.id == carrier }) {
            return .found(historyLoadFailure != nil ? .held : .queued)
        }
        guard historyLoadFailure == nil else { return .unreadable }
        if messages.contains(where: { $0.id == carrier }) { return .found(.message) }
        guard heldQueueFileProblem == nil,
              let history = Self.storedMessageIds(at: conversationFileURL),
              let queue = Self.storedMessageIds(at: pendingMidTurnFileURL) else { return .unreadable }
        if queue.contains(carrier) { return midTurnQueueFileLeadsMemory ? .found(.queued) : .unreadable }
        if history.contains(carrier) { return .unreadable }
        return .absent
    }

    func isPhoneSignInAddress(_ text: String) -> Bool {
        CallbackPaste.looksLikeCallback(text)
    }

    func takePhoneSignIn(_ text: String) async -> String? {
        let taken = await takeSignInPaste(text)
        return taken.reportedBySignIn ? nil : taken.reply
    }

    // MARK: The removal gate

    /// Asked before history is replaced whole (a wipe, a Mind import): nil
    /// when it may go on. A replacement takes every store with it, also a
    /// copy that only a file holds (the item of an uncertain save, which
    /// is in no store in memory): so it waits for every receipt to be
    /// settled, whatever memory holds. With no phone link the answer is
    /// nil without looking at anything.
    func phoneReplacementRefusal() -> String? {
        guard let phoneLink else { return nil }
        switch phoneLink.removalGate() {
        case .clear:
            return nil
        case .blocked:
            return "a message from the phone app has not been confirmed to it yet"
        case .unknown:
            return "the phone link's files are not known right now"
        }
    }

    /// Asked wherever messages leave the stores one by one (archiving,
    /// pruning, the tool loop, background pruning): nil when the removal
    /// may go on, otherwise why it must not happen now.
    ///
    /// A carrier is a user message whose origin is the app chat. With no
    /// phone link (the switch off, or nothing ever paired) the answer is
    /// nil without looking at anything; with no carrier among what would
    /// leave, the link is not asked.
    func phoneCarrierRemovalRefusal(of removed: [Message]) -> String? {
        guard let phoneLink else { return nil }
        let carriers = removed.filter { $0.role == .user && $0.originChannel?.kind == .phone }
        guard !carriers.isEmpty else { return nil }
        switch phoneLink.removalGate() {
        case .clear:
            return nil
        case .blocked(let ids):
            let held = Set(ids)
            guard carriers.contains(where: { held.contains($0.id.uuidString) }) else { return nil }
            return "a message from the phone app has not been confirmed to it yet and stays in history until it is"
        case .unknown:
            return "the phone link's files are not known right now; messages from the phone app stay in history until they are"
        }
    }
}
