import BrigliaLink
import Foundation
import NIOCore
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// What the phone link's host asks of the assistant it serves: the inbound
/// core and its stores. `ConversationManager` in production; a small store
/// in the selftest's compositions.
@MainActor
protocol PhoneLinkCarriers: AnyObject {
    /// Hands a phone's text to the inbound core as a message whose id is
    /// `id`, under "nothing starts before the carrier is saved", and says
    /// what became of the carrier.
    func savePhoneCarrier(id: String, text: String) async -> CarrierOutcome
    /// Whether a carrier is in the stores: found, readably absent, or not
    /// known. Never "absent" for a store that could not be read.
    func lookupPhoneCarrier(id: String) -> LookupResult
    /// Whether a text is a sign-in address (it then never becomes a
    /// message).
    func isPhoneSignInAddress(_ text: String) -> Bool
    /// Hands the address to the sign-in. The fixed reply for the sender,
    /// or nil when the sign-in reports its own result.
    func takePhoneSignIn(_ text: String) async -> String?
    /// Routing (stage S5b). Whether the assistant takes a phone's texts
    /// now: false until its own startup recovery has run, and the texts
    /// then wait in this host (they are not refused and not stored).
    var phoneIntakeIsOpen: Bool { get }
    /// The same, and whether this call was the text's first acceptance (a
    /// turn started, queued, or held): false for a resend of a text that
    /// a store already holds, and for a text that was not taken. A first
    /// acceptance is what is copied to the assistant's other phones (stage
    /// S6), once.
    func savePhoneCarrierReportingFirst(id: String, text: String) async -> (outcome: CarrierOutcome, first: Bool)
    /// A phone was paired just now (the pairing itself, not a recovery
    /// that finds it): pairing counts as use of the app chat, and the
    /// other channels are told (stage S6).
    func phoneWasPaired(_ device: LinkDevice)
    /// The phones a text for the app chat goes to are not the ones they
    /// were (a pairing, a removal, the first look after a start).
    func phoneAudienceChanged()
    /// Whether a pairing may complete now (stage S6): false while the
    /// assistant's memory is being replaced (`/deleteuserdata`, a Mind
    /// import) or an update has paused admission. A pairing request that
    /// arrives then is not opened: nothing is read or written for it, no
    /// try of the code is spent, and the phone's own repeats finish the
    /// pairing afterwards if the code still stands.
    var phonePairingIsAdmitted: Bool { get }
    /// Stage S8: the `state` that answers a phone's `state_get`, built
    /// read-only (no turn, no write, not history, the latest channel
    /// unmoved). Nil: no answer (the phone's own rule covers an unanswered
    /// inquiry).
    func phoneState(_ request: ControlMessage, context: PhoneRequestContext) async -> ControlMessage?
    /// Stage S8: runs a phone's `command`, `route_set` or `stop` and says
    /// what its `result` is. `deliver` may be called with the result as
    /// soon as it is known, before the return: a captured command does so
    /// before its follow-up notices are released (they come after the
    /// result), and a command that replaces the process before it returns
    /// (`/restart`, `/upgrade`) does so before the exec. The first of the
    /// two is the one taken.
    func runPhoneRequest(_ request: ControlMessage, context: PhoneRequestContext,
                         deliver: @escaping @MainActor (PhoneRequestResult) -> Void) async -> PhoneRequestResult
    /// Handle a numbered assistant operation only. Check the original
    /// validity at commit and keep blocking work off the actor. For a live
    /// enrollment use request.service and request.context, and await
    /// outcome.publishOnce() here before returning request.receipt(outcome.result).
    /// A lost grant does not change a committed public outcome. Throw if
    /// the outcome is unknown. Never turn a write error into a refusal.
    func runPhoneOperation(_ request: PhoneOperationRequest) async throws -> PhoneOperationReceipt
    /// Stage S9a: runs a phone's `key_add`, `key_replace`, `server_save`
    /// or `server_check` and says what its `provider_result` is. Nothing of
    /// the request (its key) is kept: only the result's code and masked
    /// state come back. Stage S9b: also `siwc`, `chatgpt_computer_login`
    /// and `remove` (the sign-in address is kept nowhere either).
    func runPhoneProviderRequest(_ request: ControlMessage, context: PhoneRequestContext) async -> PhoneProviderResult
    /// Stage S10: a text of a phone, with the item id and the phone, so
    /// that the files it sent ahead of it (`of` naming this id) join it.
    func savePhoneCarrierReportingFirst(id: String, text: String, itemID: String, device: String) async -> (outcome: CarrierOutcome, first: Bool)
    /// Stage S10: a file of a phone, fetched, checked and decrypted. Its
    /// carrier is saved only once its bytes are durably stored, so the
    /// acknowledgement means the bytes are safely held.
    func savePhoneFile(_ file: PhoneInboundFile) async -> PhoneFileOutcome
    /// Stage S10: time passes for the files that wait for their text.
    func phoneFilesTick() async
    /// Stage S11: whether a fallback of a Briglia-initiated message can be
    /// handed to Telegram now (Telegram is paired and its channel runs).
    var phoneFallbackIsPossible: Bool { get }
    /// Stage S11: hands a fallback to Telegram's own send path (its
    /// retries and parking). Called after the attempt was recorded; the
    /// text already carries its mark.
    func handPhoneFallback(_ text: String)
    /// "Reset phone link" on the first assistant is for the whole computer:
    /// the same reset here, now. Also finishes one that was cut off. False: not done, and it is asked again.
    func resetWithComputer(_ link: PhoneLinkService) -> Bool
}

extension PhoneLinkCarriers {
    func resetWithComputer(_ link: PhoneLinkService) -> Bool {
        PhoneLinkEpoch.writeFresh(directory: link.dataDirectory) == .written && link.reset() == .taken
    }
    func savePhoneCarrierReportingFirst(id: String, text: String, itemID: String, device: String) async -> (outcome: CarrierOutcome, first: Bool) {
        await savePhoneCarrierReportingFirst(id: id, text: text)
    }
    func savePhoneFile(_ file: PhoneInboundFile) async -> PhoneFileOutcome {
        PhoneFileOutcome(outcome: .saved(.refused(code: PhoneLinkService.unsupportedCode)), notice: nil)
    }
    func phoneFilesTick() async {}
    var phoneFallbackIsPossible: Bool { false }
    func handPhoneFallback(_ text: String) {}
    var phoneIntakeIsOpen: Bool { true }
    func savePhoneCarrierReportingFirst(id: String, text: String) async -> (outcome: CarrierOutcome, first: Bool) {
        let outcome = await savePhoneCarrier(id: id, text: text)
        if case .saved(let what) = outcome, what == .message || what == .queued || what == .held { return (outcome, true) }
        return (outcome, false)
    }
    func phoneWasPaired(_ device: LinkDevice) {}
    func phoneAudienceChanged() {}
    var phonePairingIsAdmitted: Bool { true }
    func phoneState(_ request: ControlMessage, context: PhoneRequestContext) async -> ControlMessage? { nil }
    func runPhoneRequest(_ request: ControlMessage, context: PhoneRequestContext,
                         deliver: @escaping @MainActor (PhoneRequestResult) -> Void) async -> PhoneRequestResult {
        PhoneRequestResult(ok: false, code: PhoneLinkService.unsupportedCode, lines: [])
    }
    func runPhoneProviderRequest(_ request: ControlMessage, context: PhoneRequestContext) async -> PhoneProviderResult {
        .refused(PhoneLinkService.unsupportedCode)
    }
    func runPhoneOperation(_ request: PhoneOperationRequest) async throws -> PhoneOperationReceipt {
        try request.unavailable()
    }
}

/// Stage S8 (Codex round 1, R2): whether a phone's request still has the
/// authority it was admitted under. Revoked by the host when that ends:
/// its phone is removed or paired again (a new pairing generation), the
/// link is stopped or recovered from its files, or the wipe generation
/// moves. Lock-protected: read at the settings writer's decision point,
/// from any executor. Checked before a handler starts, after every wait,
/// and before the first write; work that is already writing finishes
/// under the lifecycle rules it always had.
final class PhoneRequestValidity: @unchecked Sendable {
    private let lock = NSLock()
    private var revoked = false
    private let permission: PhonePermission?
    init(permission: PhonePermission? = nil) { self.permission = permission }

    /// Ends with either of the two, and like them only on a real no.
    convenience init(_ lifetime: PhoneRequestValidity, with transport: PhoneRequestValidity) {
        self.init(permission: PhonePermission(handoff: { commit in
            guard lifetime.isValid, transport.isValid, lifetime.isValid else { return false }
            commit()
            return true
        }, look: { try lifetime.look() && transport.look() && lifetime.look() }))
    }

    func revoke() { lock.withLock { revoked = true } }
    var isRevoked: Bool { lock.withLock { revoked } }
    /// False while a lock is busy, but only a real no is permanent.
    var isValid: Bool { (try? look()) ?? false }
    /// True on a real no only, not while a lock is busy.
    var isDenied: Bool { (try? look()) == false }

    /// One look. Throws while a lock is only busy, which is no answer.
    fileprivate func look() throws -> Bool {
        if isRevoked { return false }
        if let permission, try !permission.look() { revoke() }
        return !isRevoked
    }

    /// Waits out a lock that is only busy. Never while holding one.
    @MainActor func settled() async -> Bool {
        if let now = try? look() { return now }
        return await Task.detached { self.waited() }.value
    }

    /// The same, on a worker only.
    fileprivate func waited() -> Bool {
        (try? AssistantChanges.wait(seconds: 2) { try look() }) ?? false
    }

    struct Revoked: Error, CustomStringConvertible {
        var description: String { "the phone request lost its authority (its phone was removed or paired again, or the link was stopped or recovered)" }
    }

    func check() throws { if !isValid { throw Revoked() } }
}

/// Stage S8 (plan §3.8): what a typed request is handled with, made when
/// the link handed it on and passed explicitly into the handler and into
/// anything it defers. Nothing is read from a service-wide "current
/// request".
struct PhoneRequestContext: Sendable, Equatable {
    /// The phone that sent it (the seal's signer).
    let device: LinkPublicKey
    let requestID: String
    /// Its pairing generation, and the assistant's wipe generation, when
    /// the request was accepted.
    let pairingGeneration: Int64
    let wipeGeneration: Int64
    /// Revoked when that authority ends (Codex round 1, R2).
    let validity: PhoneRequestValidity
    // Only the dispatcher can attach this identity. Reconstructing the
    // value, even with a borrowed validity, does not copy the registration.
    fileprivate weak var inquiry: PhoneInquiry?
    fileprivate weak var enrollment: PhoneRequestValidity?
    fileprivate weak var picker: PhonePickerRegistration?

    init(device: LinkPublicKey, requestID: String, pairingGeneration: Int64,
         wipeGeneration: Int64, validity: PhoneRequestValidity) {
        self.device = device
        self.requestID = requestID
        self.pairingGeneration = pairingGeneration
        self.wipeGeneration = wipeGeneration
        self.validity = validity
    }

    /// Where its follow-up notices go: the app chat.
    var address: ChannelAddress { PhoneLinkService.address }

    static func == (one: PhoneRequestContext, other: PhoneRequestContext) -> Bool {
        one.device.hex == other.device.hex && one.requestID == other.requestID
            && one.pairingGeneration == other.pairingGeneration && one.wipeGeneration == other.wipeGeneration
    }
}

/// One live discovery callback. Capture once, pass lifetime to workers,
/// and check this same registration again on the actor after each wait.
/// The token alone proves neither membership nor manager admission.
final class PhoneInquiry: Sendable {
    let assistant: LinkPublicKey
    let device: LinkDevice
    var association: LinkAssociation? { device.association }
    let extra: PhoneExtraPicker.Pin?
    @MainActor final class Delivery {
        nonisolated init() {}
        var permission: PhonePermission?
    }
    let delivery = Delivery()
    let pickerLaunch: PhoneOperationActivation.Launch
    let lifetime: PhoneRequestValidity
    let transport: PhonePermission
    fileprivate let message: ControlMessage
    fileprivate let epoch: Int
    fileprivate let wipe: Int64

    fileprivate init(service: PhoneLinkService, message: ControlMessage, epoch: Int, assistant: LinkPublicKey,
                     device: LinkDevice, extra: PhoneExtraPicker.Pin?, context: PhoneRequestContext,
                     connection: PhoneRequestValidity, route: PhoneRequestValidity,
                     admission: LiveRename.Admission.Ticket?, pickerLaunch: PhoneOperationActivation.Launch) {
        self.assistant = assistant
        self.device = device
        self.extra = extra
        self.pickerLaunch = pickerLaunch
        self.message = message
        self.epoch = epoch
        wipe = context.wipeGeneration
        // Never call validity.isValid here. It can take membership locks.
        // All three revocations are monotonic and read one lock at a time.
        transport = PhonePermission(check: {
            [weak service, weak validity = context.validity, weak connection, weak route] in
            service != nil && validity?.isRevoked == false && connection?.isRevoked == false &&
                route?.isRevoked == false && admission?.current != false
        })
        lifetime = PhoneRequestValidity(permission: transport)
    }

    @MainActor
    func isCurrent(in service: PhoneLinkService, for message: ControlMessage,
                   context: PhoneRequestContext, carriers: PhoneLinkCarriers) -> Bool {
        context.inquiry === self && service.registeredInquiry(message, context: context, carriers: carriers) === self &&
            pickerLaunch.current
    }
}

/// Additional vetoes for an ordinary main callback. The dispatcher alone
/// owns the submission, transport and task. A session is never a grant.
struct PhoneEnrollmentSession: Sendable {
    let device: LinkDevice
    let epoch: Int
    let connection: PhoneRequestValidity
    let route: PhoneRequestValidity
    let expires: LinkTime
    let launch: PhoneOperationActivation.Launch

    func connected(at now: LinkTime) -> Bool {
        now <= expires && connection.isValid && route.isValid && launch.current
    }

    static func sameSubmission(_ operation: AssistantOperation, original: AssistantOperation,
                               context: PhoneRequestContext, validity: PhoneRequestValidity,
                               id: String, device: String, pairing: Int64, wipe: Int64) -> Bool {
        context.validity === validity && context.device.hex == device && context.pairingGeneration == pairing &&
            context.wipeGeneration == wipe && LinkText.same(id, context.requestID) &&
            operation.json.encoded().utf8.elementsEqual(original.json.encoded().utf8)
    }

    func matches(_ phone: LinkDevice, context: PhoneRequestContext, epoch: Int,
                 connection: PhoneRequestValidity?, route: PhoneRequestValidity?) -> Bool {
        self.epoch == epoch && self.connection === connection && self.route === route &&
            device.association == nil && phone.association == nil &&
            phone.key == device.key && phone.key == context.device && phone.pairedAt == device.pairedAt &&
            phone.pairingGeneration == device.pairingGeneration && phone.pairingGeneration == context.pairingGeneration &&
            phone.wipeAcknowledged == device.wipeAcknowledged && phone.wipeAcknowledged == context.wipeGeneration
    }
}

/// Only the Link that accepted the numbered item can issue this identity.
/// Workers can lose permission independently of the transport's obligation
/// to finish the receipt. No membership or settings readers in lifetime.
@MainActor
final class PhonePickerRegistration {
    let pickerLaunch: PhoneOperationActivation.Launch
    let extra: PhoneExtraPicker.Pin?
    fileprivate weak var carrier: PhoneLinkCarriers?
    fileprivate weak var writer: SettingsWriter?
    fileprivate let epoch: Int
    fileprivate let assistant: LinkPublicKey
    fileprivate let device: LinkDevice
    fileprivate let receipt: ReceiptKey
    fileprivate let body: Data
    fileprivate weak var transport: PhoneRequestValidity?
    fileprivate weak var connection: PhoneRequestValidity?
    fileprivate weak var route: PhoneRequestValidity?
    fileprivate let validity: PhoneRequestValidity
    nonisolated let lifetime: PhoneRequestValidity
    private let barrier: Barrier
    private let routingGeneration: Int?
    private let settingsStamp: String?
    private var token: SettingsCommitGate.Token?
    private weak var invocation: PhonePickerWrite?
    private var needsBarrier = false
    private var barrierTask: Int?
    fileprivate var running = false

    // The writer uses child tasks for preparation, the barrier and the
    // locked decision. Only descendants of this callback can cross it.
    @TaskLocal fileprivate static var callback: PhonePickerRegistration?

    /// beginBrowserSettingsMutation synchronously raises isRestoringMind,
    /// then browserSettingsMutation. Each observer calls the service just
    /// BEFORE advancing renameAdmission. Account for exactly those two
    /// advances. A close/reopen or writer replacement cannot be absorbed.
    private final class Barrier: @unchecked Sendable {
        private let lock = NSLock()
        private let ticket: LiveRename.Admission.Ticket?
        private var advances: UInt64 = 0
        private weak var caller: PhoneRequestValidity?

        init(_ writer: SettingsWriter?) { ticket = writer?.renameAdmission.ticket() }

        func attach(_ validity: PhoneRequestValidity) {
            lock.withLock { caller = validity }
        }

        var current: Bool {
            let (validity, offset) = lock.withLock { (caller, advances) }
            guard validity?.isRevoked == false else { return false }
            guard let ticket else { return true }
            return ticket.admission.ticket().generation == ticket.generation &+ offset
        }

        var raised: Bool { lock.withLock { advances == 2 } }

        func advance(second: Bool) -> Bool {
            guard ticket != nil, current else { return false }
            return lock.withLock {
                guard advances == (second ? 1 : 0) else { return false }
                advances += 1
                return true
            }
        }
    }

    fileprivate init(carrier: PhoneLinkCarriers, writer: SettingsWriter?, epoch: Int,
                     assistant: LinkPublicKey, device: LinkDevice, receipt: ReceiptKey,
                     operation: AssistantOperation, transport: PhoneRequestValidity,
                     connection: PhoneRequestValidity, route: PhoneRequestValidity,
                     pickerLaunch: PhoneOperationActivation.Launch, extra: PhoneExtraPicker.Pin?) {
        self.extra = extra
        self.pickerLaunch = pickerLaunch
        self.carrier = carrier
        self.writer = writer
        let manager = carrier as? ConversationManager
        routingGeneration = manager?.modelRoutingGeneration
        settingsStamp = manager?.serviceConfigStamp
        self.epoch = epoch
        self.assistant = assistant
        self.device = device
        self.receipt = receipt
        self.transport = transport
        self.connection = connection
        self.route = route
        body = Data(operation.json.encoded().utf8)
        let barrier = Barrier(writer)
        self.barrier = barrier
        let lifetime = PhoneRequestValidity(permission: PhonePermission(check: {
            [weak transport, weak connection, weak route] in
            transport?.isRevoked == false && connection?.isRevoked == false &&
                route?.isRevoked == false && barrier.current && !HostExitPlan.closing
        }))
        self.lifetime = lifetime
        // The operation guard also checks this at each reservation rename.
        validity = PhoneRequestValidity(lifetime, with: transport)
        barrier.attach(validity)
    }

    fileprivate func invalidate() {
        if Self.callback === self, running, token != nil, let writer, needsBarrier, let invocation,
           !invocation.cancelled.isRevoked, !lifetime.isRevoked,
           let manager = carrier as? ConversationManager, manager.isRestoringMind,
           manager.pickerAdmissionOpen, manager.settingsWriterStorage === writer, writer.host === manager,
           writer.gate.isHeld, !writer.gate.holderInDurablePhase,
           writer.gate.tokenHeldByCurrentTask == nil,
           writer.gate.queued == 0, writer.gate.admissionClosedReason == nil,
           let task = SettingsCommitGate.currentTaskKey(), !Task.isCancelled,
           barrierTask == nil || barrierTask == task,
           barrier.advance(second: manager.browserSettingsMutation) {
            barrierTask = task
            return
        }
        lifetime.revoke()
    }

    fileprivate func admits(_ manager: ConversationManager, underBarrier: Bool) -> Bool {
        guard let writer, manager.settingsWriterStorage === writer, writer.host === manager,
              SettingsClient.inProcessWriter === writer, writer.gate.admissionClosedReason == nil,
              writer.gate.queued == 0, manager.pickerAdmissionOpen,
              manager.browserSettingsMutation == underBarrier, manager.isRestoringMind == underBarrier,
              barrierTask == nil || barrier.raised,
              !underBarrier || (barrier.raised && invocation != nil && writer.gate.isHeld) else { return false }
        // The acquiring task binds the token on the first writer check.
        // Until then a different settings holder or intervening reload
        // ends this callback. The writer's own reconciliation comes later.
        if token == nil {
            return (!writer.gate.isHeld || (Self.callback === self && writer.gate.tokenHeldByCurrentTask != nil))
                && manager.modelRoutingGeneration == routingGeneration && manager.serviceConfigStamp == settingsStamp
        }
        return writer.gate.isHeld
    }

    func bind(_ writer: SettingsWriter) -> Bool {
        guard Self.callback === self, self.writer === writer, let manager = carrier as? ConversationManager,
              writer.host === manager, running, lifetime.isValid,
              let held = writer.gate.tokenHeldByCurrentTask, token == nil || token == held else { return false }
        token = held
        return true
    }

    func owns(_ writer: SettingsWriter) -> Bool {
        guard Self.callback === self, self.writer === writer, let token, writer.gate.isHeld else { return false }
        if let held = writer.gate.tokenHeldByCurrentTask { return held == token }
        return invocation != nil
    }

    // The first journal handoff runs on the acquiring task. The gate
    // does not expose its token to children. Pin the private invocation
    // here before any child can stage or make the locked decision.
    func permits(_ write: PhonePickerWrite, underBarrier: Bool) -> Bool {
        guard let writer, owns(writer), write.owner.access.phoneContext?.picker === self else { return false }
        if let invocation {
            return invocation === write && (!underBarrier || (needsBarrier && barrier.raised))
        }
        guard !underBarrier, !needsBarrier, writer.gate.tokenHeldByCurrentTask == token else { return false }
        invocation = write
        return true
    }

    // Only the writer's locked, write-free decision can request this
    // transition. The second pass must be the same invocation.
    func expectBarrier(for write: PhonePickerWrite) {
        guard invocation === write, !barrier.raised else { return }
        needsBarrier = true
    }
}

extension ConversationManager {
    // Shared by Link intake and the standalone picker read. The reader
    // checks its own writer token separately after admission.
    var pickerAdmissionOpen: Bool {
        !enrollmentPending && assistantsMenuOperations == 0 && mainWorkObstacle == nil
    }

    // The active discovery slot itself counts as enrollmentPending. Only
    // the initial admission can require an empty slot and an idle writer.
    var mainEnrollmentReady: Bool {
        MemberEntry.current != nil && upgradeMonitorTask?.isCancelled == false &&
            mainWorkObstacle == nil && phonePickerRuntimeReady && directoryActivity.admitted
    }

    /// Why the first assistant can't answer a question about the assistants
    /// just now, nil when it can. Reading the list needs no more than this:
    /// an update check, a delivery or an archive at work don't touch it. The
    /// name goes into the log when a phone gets no list.
    var mainWorkObstacle: String? {
        if !isPolling { return "not started" }
        if !startupRecoveryDone { return "still starting" }
        if runMode != .full { return "no AI provider" }
        if !phoneIntakeIsOpen { return "phone intake closed" }
        if admissionPaused || upgradeParkedFor != nil { return "paused for an update" }
        if ordinaryUpgradeRunning || upgradeExecution != nil || upgradeRepairTask != nil ||
            publicationCancellation != nil { return "update running" }
        if archiveExitPending || upgradeWorkerClosing || upgradeShutdown.exiting || upgradeMonitorTask?.isCancelled == true ||
            HostQuit.shared.accepted || HostQuit.shared.sealed || HostExitPlan.closing { return "stopping" }
        if botSwitchCutoverInProgress { return "bot switch" }
        if mainIdentityRequest != nil { return "phone key being made" }
        if settingsApplyTask != nil { return "settings being applied" }
        if mindHistorySwapInProgress || memoryReplacementLock != nil { return "memory being replaced" }
        return nil
    }
}

/// Stage S8: what a request's `result` says.
struct PhoneRequestResult: Sendable, Equatable {
    var ok: Bool
    var code: String
    var lines: [String]
}

/// Why the host did not take something.
enum PhoneLinkRefusal: Error, Equatable {
    /// This instance was stopped (or never started).
    case stopped
    /// The link's files are not known now; nothing was written.
    case filesNotKnown
    /// The save reported a failure and the files, read back, are as they
    /// were.
    case storage
    /// The link said no without writing.
    case link(LinkFailure)
    /// Not the app chat's address.
    case address
    /// The relay addresses of a pairing offer: one of them is not an
    /// address this build dials, or they are not the saved ones while a
    /// phone is paired (it was told the saved ones; changing them is
    /// stage S6).
    case relays
    /// The offer does not fit a pairing code (the name, the number of
    /// addresses).
    case offer
    /// Files and voice notes are stage S10.
    case notInThisStage
    /// A text for every phone, and no phone is paired: there is nobody to
    /// write it for (the link would write nothing and say nothing).
    case noPhone
    /// A reset while a phone's text is inside the assistant or waits for
    /// it (stage S6): asked again in a moment.
    case busy
    /// (0.2.80) A pairing offer would make the assistant's key while the
    /// pairing file lists a phone (or cannot be read): those phones paired
    /// with a key that is missing, and a new key must not adopt them.
    case orphanedFiles
}

/// What became of something the host was asked to do. Three outcomes, each
/// said as what it is (plan §26 row 23).
enum PhoneLinkOutcome: Equatable {
    case taken
    /// Nothing was written.
    case refused(PhoneLinkRefusal)
    /// The operation's own save reported a failure and the files could not
    /// be read back. Not a refusal: asking again could do it twice.
    case unknown
}

/// The assistant's end of the phone link inside the running assistant
/// (experimental phone channel, stage S5a): the one owner of the link's
/// state, its files and its relay connections, and the `.phone` channel of
/// `ConversationManager`.
///
/// **One serialized owner.** Everything here runs on the main actor, the
/// actor that owns history, the queues, archiving and pruning. A call into
/// the link, and every save it makes, happens between two suspension points
/// of that actor; the removal gate and the carrier lookups are synchronous
/// questions with no hop between the answer and its use.
///
/// **Admission (G).** `started` is true from `start()` until `stop()`.
/// Every outside entry asks it first; after `stop()` nothing acts, whatever
/// is called on the instance. `stop()` is an admission barrier, unlike the
/// S4 hosts' (plan §26 row 25 (c)).
///
/// **The files are known (U).** `usable()`: the link is `ready` and no save
/// has reported a failure since the link was last recovered from its
/// files, looked at now. `AssistantLink` keeps its memory when a save
/// fails, and the save may have replaced the file, so its memory is no
/// evidence then. When the files are not known the relay set is ended at
/// once (`RelaySet.shut`), nothing the link returned from memory is
/// transmitted or run, what waited for the inbound core is dropped (the
/// receipts say what is owed), and the link is recovered from its files,
/// receipts first, at the next tick.
///
/// **The epoch (E).** A counter that moves at `start()`, at `stop()`, at
/// every recovery and whenever the files stop being known. Work that
/// suspends (the inbound core, the sign-in) captures it first and compares
/// it when it resumes: a difference means the link it worked for is gone,
/// and nothing is given to the link in memory. What it did is found by the
/// recovery that is then asked for (`recoverSoon`).
///
/// **Work is never an argument of its guard.** A piece of kept work is
/// taken after the look, run, and its effects handed over as a value.
///
/// **The channel never throws.** `ConversationManager.sendText` parks a
/// send its channel throws for and tries it again later, in a queue that
/// stops at its first failure (it was made for Telegram's outages). A
/// refusal of this host is never a matter of trying again from outside:
/// what the files will allow later the host keeps itself (`held`), and
/// what no later try can change (stopped, another chat id, no phone
/// paired, the link's own no) is counted (`refusedSends`) and not repeated. (Whether the
/// text is in the assistant's history is the caller's matter: a reply is
/// appended there before it is sent, a notice is not.)
@MainActor
final class PhoneLinkService: ChatChannel {
    nonisolated var kind: ChannelKind { .phone }

    /// One app chat per assistant, however many phones are paired.
    static let chatId = "app"
    static let address = ChannelAddress(kind: .phone, chatId: chatId)
    /// The answer to what this stage does not do yet (requests: S8, S9;
    /// files: S10).
    static let unsupportedCode = "unsupported"

    struct Configuration: Sendable {
        var timing = RelayTiming()
        var tickMilliseconds: Int64 = 1_000
        /// How an address of the relays file becomes an endpoint.
        /// Production: `wss://` with the system trust store, nothing else.
        var endpoint: @Sendable (String) -> RelayEndpoint? = { try? RelayEndpoint(address: $0) }
        /// Stage S10: how a file host or a file URL becomes an endpoint.
        /// By default nothing: a configuration made for a test or a lab
        /// can never reach a host on the network. Production
        /// (`phoneLinkProductionConfiguration`): `https://` with the system
        /// trust store, no private address (`BlobEndpoint`).
        var blobEndpoint: @Sendable (String) -> BlobEndpoint? = { _ in nil }
        /// Stage S10: the file hosts. By default none (a test or a lab:
        /// a file goes through the relays or is refused). Nil: the
        /// user's own, then the default list (production only).
        var blobHosts: [String]? = []
        var blobTiming = BlossomClient.Timing()
        /// Set by `phoneLinkProductionConfiguration` only.
        var production = false
        var mainMembership: PhoneMainMembership?
        var extraMembership: PhoneExtraMembership?
        /// Stage S11: where pings go. By default nowhere (a test or a lab
        /// can never reach a push service on the network); production
        /// takes `PhoneDelivery.pushChoice` (the release's Worker, or the
        /// owner's setting on this computer).
        var pushEndpoint: BlobEndpoint? = nil
        /// Where `pushEndpoint` came from, for status and doctor.
        var pushSource: String? = nil
        /// Stage S11: the fallback's switch and delays, the ping rules.
        var delivery = PhoneDeliveryRules()
    }

    /// Phone links made in this process with the production configuration
    /// (the selftests assert none: their configuration must be their own).
    nonisolated(unsafe) private static var productionLinks = 0
    private static let productionLock = NSLock()
    nonisolated static var productionLinksMade: Int { productionLock.withLock { productionLinks } }

    /// Why the link is not running.
    /// Whether a text for the app chat has a phone to go to (routing,
    /// stage S5b). `paired`: the files are known now and a phone is
    /// paired. `none`: no phone can get it (not started, stopped, no key,
    /// or the files are known and no phone is paired). `notKnown`: the
    /// files are not known now, so neither is who is paired.
    enum Reach: Equatable, Sendable {
        case paired
        case none
        case notKnown
    }

    enum Pause: Equatable, Sendable {
        /// There is no phone key: nothing was ever paired here.
        case noKey
        case keyUnreadable
        case relaysUnreadable
        case file(LinkFile)
        /// A save reported a failure; recovery is due.
        case failedSave
        case stopped
    }

    struct Snapshot: Sendable {
        var started: Bool
        var epoch: Int
        var pause: Pause?
        var phase: AssistantLink.Phase?
        var devices: [LinkDevice]
        var wipeGeneration: Int64
        var relaysUp: Int
        var hasSet: Bool
        var waiting: Int
        var counted: [String: Int]
        var paired: Int
        var unpaired: Int
        var recoveries: Int
        var setsMade: Int
        var ticks: Int
        var undetermined: Bool
        var heldSends: Int
        var lostSends: Int
        var outdatedSends: Int
        var refusedSends: Int
        var retiredDeliveries: Int
        var markerFailures: Int
        var unknownWraps: Int
        var mirrored: Int = 0
        var resets: Int = 0
        var erasuresOwed: Int = 0
        var pairingOpen: Bool = false
        /// The number of the pairing offer that is open (0 when none is,
        /// or when the open one was made by an earlier process).
        var offerSerial: Int = 0
        /// Relay sets ended because there was nothing left to hear.
        var idleUnplugs: Int = 0
        /// (Stage S7.) When each paired phone was last heard in this run
        /// (its key to seconds since 1970). Memory: empty after a start.
        var heard: [String: Int64] = [:]
        /// A phone's text is inside the assistant right now (the inbound
        /// core or the sign-in has it and has not returned).
        var handing: Bool = false
        /// The relay addresses of the set this host has (0 with none).
        var relayCount: Int = 0
        /// What `settleBeforeExit` did, if it ran: whether everything that
        /// was being published had been accepted by a relay when the link
        /// was stopped.
        var exitDrained: Bool?
        /// Wipes for `/deleteuserdata` that were taken.
        var userDataWipes: Int = 0
    }

    private let disk: PhoneLinkDisk
    private let keys: PhoneLinkKeyStore
    private let loop: EventLoop
    private let clock: PhoneLinkClock
    private let configuration: Configuration
    private let publisher: PhoneMainMembership?
    private let membership: PhoneExtraMembership?
    private var authority: PhoneAuthorityScope?
    private var interrupted: Set<String> = []

    private func deciding<T>(_ body: () -> T) -> T {
        let scope = authority
        scope?.begin()
        defer { scope?.end() }
        return body()
    }

    /// The phones of the link, from one look at the first assistant's list.
    /// `unchecked`: the inherited ones while that list is being written or
    /// cannot be read. That is no "no": they get nothing now, and nothing
    /// of theirs is given up. Empty as soon as the list can be read; a
    /// phone it does not name is then in neither.
    private func phones(_ link: AssistantLink) -> (allowed: [LinkDevice], unchecked: [LinkDevice]) {
        deciding {
            let inherited = link.delegatedDevices
            return (link.devices, inherited.isEmpty || authority?.view() != nil ? [] : inherited)
        }
    }

    /// One phone, by its key and pairing. Not known while it cannot be
    /// checked.
    func phone(_ key: String, pairing: Int64) -> HostStored<LinkDevice> {
        guard started, usable(), let link = machine else { return .notKnown }
        let now = phones(link)
        func same(_ device: LinkDevice) -> Bool { device.key.hex == key && device.pairingGeneration == pairing }
        if let device = now.allowed.first(where: same) { return .value(device) }
        return now.unchecked.contains(where: same) ? .notKnown : .absent
    }

    /// For work that can wait a moment: until the phones can be checked, 2 s
    /// at most.
    private func waitUntilChecked() async {
        for _ in 0..<40 {
            guard started, let link = machine, !phones(link).unchecked.isEmpty else { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// While the first assistant's list is being written, a message of a
    /// phone it let in would be refused like a stranger's. That takes an
    /// instant, so the message waits, 2 s at most. It is opened with the
    /// very look that found the list free: right after it the next one may
    /// be writing.
    private func take(_ event: RelaySetEvent, from source: RelaySet, route: PhoneRequestValidity?) async {
        guard case .wrap = event else { return handle(event, from: source, route: route) }
        for look in 0...40 {
            let done: Bool = deciding {
                if look < 40, !Task.isCancelled, started, let link = machine, !phones(link).unchecked.isEmpty,
                   authority?.busy == true { return false }
                handle(event, from: source, route: route)
                return true
            }
            if done { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func admitted(_ item: LinkInboundItem, epoch mine: Int, claim: Bool = false) -> Bool {
        deciding {
            guard started, mine == epoch, usable(), let link = machine,
                  let device = link.devices.first(where: { $0.key == item.device }),
                  link.isAuthorized(item.device, pairing: device.pairingGeneration) else {
                if mine == epoch { interrupted.insert(item.device.hex) }
                return false
            }
            if claim { handing = true }
            return true
        }
    }
    private weak var carriers: PhoneLinkCarriers?

    private var secret: LinkSecretKey?
    private var machine: AssistantLink? {
        didSet { grantTransition?.revoke() }
    }
    private var grantTransition: PhoneRequestValidity? {
        didSet { if grantTransition != nil { invalidatePhoneAdmissions() } }
    }
    /// Where a test can step into a grant: this link was looked at, both
    /// sides agreed on it, it is about to be made, it is saved, it is made.
    enum GrantMoment { case looked, agreed, prepared, saved, made }
    var grantStepForTesting: (@MainActor (GrantMoment) async -> Void)?
    private var intake = LinkIntake()
    private var entropy = SystemEntropy()
    private var set: RelaySet?
    private var pump: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var relaysUp = 0
    /// The phones the host believes paired (the link forgets one at the
    /// moment it is unpaired).
    private var known: [String: LinkPublicKey] = [:]
    /// The phones a text for every phone went to when the files were last
    /// known (key to pairing generation). Not reset by a recovery: it is
    /// what `phoneAudienceChanged` is told against.
    private var audience: [String: Int64]?
    // A ceiling for a terminal restart captured during failed recovery.
    // Never used to authorize a step or to send without fresh validation.
    private var restartCandidates: [UpgradeAuthority] = []
    private var started = false
    private var epoch = 0
    private var pause: Pause? = .stopped {
        didSet { if pause != nil { invalidatePhoneAdmissions() } }
    }
    /// The saves that had reported a failure when the link was last
    /// recovered from its files.
    private var failuresSeen = 0
    /// Something happened that only a recovery from the files can account
    /// for (an outcome that could not be given to the link).
    private var recoverSoon = false {
        didSet { if recoverSoon { invalidatePhoneAdmissions() } }
    }
    /// Texts handed on by the link and not yet given to the inbound core.
    private var waiting: [LinkInboundItem] = []
    private var draining = false
    /// What a kept text was for: the link's wipe generation and the phones
    /// paired then (key to pairing generation). A text is written only into
    /// the link it was for: not after a wipe, and not for a phone that was
    /// paired while it was kept.
    private struct Scope: Equatable {
        var wipe: Int64
        var audience: [String: Int64]
        let delegated: Set<String>

        init(_ link: AssistantLink, _ phones: (allowed: [LinkDevice], unchecked: [LinkDevice])) {
            wipe = link.wipeGeneration
            delegated = Set(link.delegatedAssociations.map { $0.device.hex })
            audience = [:]
            for device in phones.allowed + phones.unchecked { audience[device.key.hex] = device.pairingGeneration }
        }

        func names(_ device: LinkDevice) -> Bool { audience[device.key.hex] == device.pairingGeneration }

        /// The phones of `link` this scope still names (Codex S10 round 1,
        /// R1): see `PhoneLinkService.stillScoped`.
        func still(in link: AssistantLink, except: LinkPublicKey? = nil) -> [LinkPublicKey] {
            PhoneLinkService.stillScoped(
                wipe: wipe, audience: audience, linkWipe: link.wipeGeneration,
                devices: link.devices.map { ($0.key, $0.pairingGeneration) }, except: except)
        }
    }

    /// The phones a scope taken earlier still names now: each one paired
    /// then and still paired under the same pairing generation (a key
    /// removed and paired again is a new pairing, and is not named), minus
    /// `except`. None at all once the wipe generation moved: what was for
    /// the link before a wipe is not written after it.
    nonisolated static func stillScoped(
        wipe: Int64, audience: [String: Int64], linkWipe: Int64, devices: [(key: LinkPublicKey, generation: Int64)], except: LinkPublicKey? = nil
    ) -> [LinkPublicKey] {
        guard linkWipe == wipe else { return [] }
        return devices
            .filter { device in
                audience[device.key.hex] == device.generation && !(except.map { LinkText.same($0.hex, device.key.hex) } ?? false)
            }
            .map(\.key)
    }

    /// A text the host keeps to write later. `scope` is nil only while it
    /// is not known: the text was handed over while the files were not
    /// known, and the first recovery that ends usable says what it is for
    /// (nothing of the link can change in between).
    private enum UpdateText {
        case ambient
        case recipient(UpgradeAuthority, availability: Bool)
    }

    private struct Kept {
        var text: String
        var role: LinkEnvelope.Role
        var only: LinkPublicKey?
        var scope: Scope?
        /// For the copy of a text a phone typed (stage S6): that phone.
        var typedOn: LinkPublicKey?
        /// Stage S11: Briglia-initiated, supervised once it is written.
        var supervised = false
        /// (Codex S11 round 1, R3) A text for every phone that was kept
        /// while other phones were paired since: for those phones alone,
        /// written as ONE entry (one id, one supervision record).
        var devices: [LinkPublicKey]? = nil
        var update: UpdateText? = nil

        func isFor(_ key: LinkPublicKey) -> Bool {
            if let only { return LinkText.same(only.hex, key.hex) }
            return devices?.contains { LinkText.same($0.hex, key.hex) } ?? true
        }
    }

    private func scope(_ link: AssistantLink) -> Scope { Scope(link, phones(link)) }

    /// A send whose own save reported a failure while the files could not
    /// be read back: decided by the next recovery that ends usable, from
    /// the link as recovered, before anything else is written.
    private var undetermined: (text: String, role: LinkEnvelope.Role, only: LinkPublicKey?, counters: [String: Int64], scope: Scope, typedOn: LinkPublicKey?, supervised: Bool, devices: [LinkPublicKey]?)?
    /// Sends that were refused only because the files were not known, or
    /// because a save failed and nothing was written (see `deliver`).
    private var held: [Kept] = []
    static let maximumHeldSends = 64

    private var counted: [String: Int] = [:]
    private var paired = 0
    private var unpaired = 0
    private var recoveries = 0
    private var setsMade = 0
    private var ticks = 0
    private var lostSends = 0
    /// Kept sends that were not written because the link they were for is
    /// gone: a wipe was taken since, or the phones they were for are no
    /// longer paired as they were.
    private var outdatedSends = 0
    /// Sends of the channel that were refused for good (see the type's
    /// comment).
    private var refusedSends = 0
    /// What a relay set that is no longer this host's still delivered.
    private var retiredDeliveries = 0
    private var markerFailures = 0
    /// Copies of a phone's text handed to `flush` for another phone.
    private var mirrored = 0
    /// Resets of the phone link that were taken (stage S6).
    private var resets = 0
    /// Pairing offers this host made, and the number of the one that is
    /// open (0: none, or one made before the link was last recovered from
    /// its files: by an earlier process, or before a save that reported a
    /// failure). A surface shows, waits for and cancels its own offer
    /// only (stage S6). The number says which offer is open; it does not
    /// say whose code a phone used (`MenuPhone.phoneStatus`).
    private var offers = 0
    private var openOffer = 0
    /// When the offer numbered `openOffer` ends (seconds), as it was made.
    private var openOfferExpires: Int64 = 0
    private var idleUnplugs = 0
    /// Stage S8: typed requests of a phone whose handler is still running
    /// (a `state_get` being read, a `command`, `route_set` or `stop`).
    private var requestsInFlight = 0
    /// Stage S8: `state` answers given, and those dropped because the link
    /// or the phone changed while the state was read.
    private var statesAnswered = 0
    private var statesDropped = 0
    /// Stage S9a: `server_check` answers given, and those dropped.
    private var checksAnswered = 0
    private var checksDropped = 0
    /// Stage S9b: Sign in with ChatGPT notices bound to the app chat's
    /// identity, sent and refused (the identity had changed).
    private var boundNoticesSent = 0
    private var boundNoticesRefused = 0
    /// Durable notices not written now and left to their caller (C3).
    private var boundNoticesDeferred = 0
    @MainActor private final class MainEnrollment {
        let session: PhoneEnrollmentSession
        let delivery: PhonePermission
        let pin: PhoneOperationActivation.Enrollment
        var task: Int?

        init(_ session: PhoneEnrollmentSession, delivery: PhonePermission, pin: PhoneOperationActivation.Enrollment) {
            self.session = session
            self.delivery = delivery
            self.pin = pin
        }
    }

    /// The requests in flight and the authority each was admitted under:
    /// device key → (pairing generation, its validity). Revoked when the
    /// device leaves or is paired again, and all of them at a stop, a
    /// recovery or a wipe (Codex round 1, R2).
    private var liveRequests: [(device: String, pairing: Int64, validity: PhoneRequestValidity,
                                enrollment: AssistantOperation?, id: String, connection: PhoneRequestValidity?,
                                route: PhoneRequestValidity?, inquiry: PhoneInquiry?,
                                submission: (ReceiptKey, PhoneRequestValidity)?, picker: PhonePickerRegistration?,
                                mainEnrollment: MainEnrollment?)] = []
    private var enrollmentConnections: [String: PhoneRequestValidity] = [:]
    private var requestsRevoked = 0

    /// Also call synchronously when detaching or closing manager admission,
    /// even if the same owner can be reattached before a callback resumes.
    /// The original state response and command handlers retain their rules.
    func invalidateInquiries() {
        for entry in liveRequests { entry.inquiry?.lifetime.revoke() }
    }

    // These tokens are separate from Link receipt validity. A refused operation
    // must still settle, and a state inquiry can still return legacy lines.
    func invalidatePhoneAdmissions() {
        invalidateInquiries()
        for entry in liveRequests {
            entry.submission?.1.revoke()
            entry.picker?.invalidate()
        }
    }

    private func revokeRequests(_ which: (String, Int64) -> Bool) {
        for entry in liveRequests where which(entry.device, entry.pairing) {
            entry.inquiry?.lifetime.revoke()
            entry.submission?.1.revoke()
            entry.picker?.lifetime.revoke()
            entry.validity.revoke()
            requestsRevoked += 1
        }
        liveRequests.removeAll { which($0.device, $0.pairing) }
    }
    /// (Stage S7.) When each paired phone was last heard in this run.
    /// Memory only: what `/status` calls "connected". A recovery from the
    /// files does not unhear a phone; a phone that is no longer paired is
    /// forgotten (`reconcile`).
    private var heard: [String: LinkTime] = [:]
    /// (0.2.80, C.0) Failed writes of the confirmation record.
    private var confirmationWriteFailures = 0
    /// The canonical addresses of the relay set's endpoints, by index.
    private var dialledEndpoints: [String] = []
    /// The challenge each phone's current session was issued, and the
    /// relay configuration of its first issuance (memory only).
    private var sessionConfig: [String: (challenge: String, config: RelayConfiguration?)] = [:]
    /// A phone's text is inside the assistant: the inbound core or the
    /// sign-in was handed it and has not returned. (Not `draining`, which
    /// is also true for the moment between a drain being asked for and its
    /// first look: an update's pause asks this at any time and must not be
    /// told "busy" by a drain that finds the intake closed.)
    private var handing = false { didSet { if oldValue != handing { UpgradeWork.shared.changed() } } }
    private var requestWork = 0 { didSet { UpgradeWork.shared.changed() } }
    var upgradeWorkBusy: Bool { started && (requestWork > 0 || !waiting.isEmpty) }
    var upgradeRequestsBusy: Bool { started && (requestsInFlight > 0 || !waiting.isEmpty) }
    private var relayCount = 0
    private var exitDrained: Bool?
    private var userDataWipes = 0

    /// The number of the last pairing offer made in this process, by any
    /// instance (stage S7). It starts at a random value: a host that
    /// replaces another under a running surface, and a process that
    /// follows another under a `briglia phone pair` that still waits,
    /// never hand out a number an earlier one handed out (but for chance:
    /// one in a thousand million for a given pair of offers). A surface
    /// compares its code's number with the open offer's; a bare number
    /// still proves nothing about who paired (`MenuPhone.phoneStatus`).
    private static var lastOfferNumber = Int.random(in: 1...1_000_000_000)

    static func nextOfferNumber() -> Int {
        lastOfferNumber += 1
        return lastOfferNumber
    }

    init(
        disk: PhoneLinkDisk, keys: PhoneLinkKeyStore, loop: EventLoop, clock: PhoneLinkClock,
        configuration: Configuration = Configuration(), carriers: PhoneLinkCarriers, confirmedEmpty: Bool = false
    ) {
        self.disk = disk
        self.keys = keys
        self.loop = loop
        self.clock = clock
        self.configuration = configuration
        if configuration.production {
            publisher = AssistantProfile.isDefault && disk.directory.path == StoragePaths.dataRoot.path ? .live : nil
            membership = PhoneExtraMembership.live(directory: disk.directory)
        } else {
            publisher = configuration.mainMembership
            membership = configuration.extraMembership
        }
        self.carriers = carriers
        blobs = PhoneBlobs(directory: disk.directory, confirmedEmpty: confirmedEmpty)
        delivery = PhoneDeliverySupervisor(files: PhoneSideFiles(directory: disk.directory), rules: configuration.delivery)
        if configuration.production { Self.productionLock.withLock { Self.productionLinks += 1 } }
    }

    // MARK: Delivery supervision (stage S11)

    /// The supervisor of Briglia-initiated messages, pings and the relay
    /// state (`PhoneDelivery.swift`).
    let delivery: PhoneDeliverySupervisor
    /// What the relay set said last about each relay (refreshed by the
    /// tick, read by `/status`, the menu and `doctor`).
    private(set) var relayHealth: [(address: String, up: Bool, lastAccepted: Int64?)] = []
    private var healthLooking = false
    /// The addresses the relay set dials now (the list and the kept ones).
    private var dialled: [String] = []
    /// Relay changes taken, refused, and announcements made again.
    private(set) var relayChanges = (taken: 0, refused: 0, announcedAgain: 0)

    // MARK: Files (stage S10)

    /// The files sent to the app chat and their uploads.
    let blobs: PhoneBlobs
    private var blobUpkeep: Task<Void, Never>?
    /// Incoming files: refused for good, taken, and not fetched now.
    private var filesTaken = 0
    private var filesRefused = 0
    private var filesNotFetched = 0
    private var filesSent = 0
    private var filesInline = 0
    /// Copies of a phone's file made for the assistant's other phones, and
    /// copies that could not be made (plan §5.2; see `mirrorFile`).
    private var filesMirrored = 0
    private var fileMirrorsLost = 0
    /// (Codex S10 round 1, R3.) The copies being made for the other phones:
    /// each its own task, outside the receiving queue, so its upload never
    /// holds back what the phones send next. Ended by `stop` and by a wipe;
    /// a copy that ends early leaves its upload record for the tick.
    private var mirrors: [Int: Task<Void, Never>] = [:]
    private var mirrorSerial = 0

    var blobClient: BlossomClient {
        var client = BlossomClient(endpoint: configuration.blobEndpoint, group: loop)
        client.timing = configuration.blobTiming
        return client
    }

    private func permission(for key: LinkPublicKey) -> PhonePermission? {
        deciding {
            guard started, usable(), let link = machine, let scope = authority,
                  let device = link.devices.first(where: { $0.key == key }) else { return PhonePermission(check: { false }) }
            return scope.permission(device, wipe: link.wipeGeneration)
        }
    }

    private func uploadPermission(_ recipients: [LinkPublicKey], sender: LinkPublicKey? = nil) -> PhonePermission? {
        guard membership != nil else { return nil }
        return deciding {
            let origin = sender.flatMap { permission(for: $0) }
            let checks = recipients.compactMap { permission(for: $0) }
            let independent = checks.count < recipients.count
            return PhonePermission(check: {
                origin?.allows() != false && (independent || checks.contains(where: { $0.allows() }))
            })
        }
    }

    /// The hosts a file goes to: the configured ones in a test, else the
    /// user's own first, then the default list. Nil when the user's list
    /// cannot be read.
    var blobHosts: [String]? {
        configuration.blobHosts ?? PhoneBlobs.hosts(in: disk.directory, defaults: BlossomClient.defaultHosts)
    }

    // MARK: Start, stop

    /// Starts, or starts again: the former relay set and ticker end, the
    /// epoch moves, then the link is recovered from its files (receipts
    /// first) and only then are relays dialled. Nothing is awaited.
    func start() {
        started = true
        revive()
        startTicker()
    }

    private func startTicker() {
        ticker?.cancel()
        ticker = nil
        let nanoseconds = UInt64(max(configuration.tickMilliseconds, 10)) * 1_000_000
        ticker = Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: nanoseconds)
                // (A ticker that was ended while it slept does not tick.)
                guard !Task.isCancelled else { return }
                self?.tick()
            }
        }
    }

    /// Ends this instance: from the first line on, no entry acts. The
    /// relay set is ended in this step (`shut`, which revokes its authority
    /// before it returns), not after the wait: `RelaySet.stop()` is an
    /// asynchronous function of another executor, and what it does first
    /// would otherwise happen a hop later. What the host kept to send is
    /// memory of a link that ends here: it is dropped and counted, so a
    /// later start of this instance sends only what the files hold.
    func stop() async {
        grantTransition?.revoke()
        started = false
        epoch += 1
        endMirrors()
        revokeRequests { _, _ in true }
        pause = .stopped
        ticker?.cancel()
        ticker = nil
        workSaid = nil
        lostSends += held.count
        held = []
        // (Whether this one was written is what the file says.)
        undetermined = nil
        audience = nil
        restartCandidates = []
        heard = [:]
        let ending = set
        let pump = self.pump
        retire()
        await ending?.stop()
        _ = await pump?.value
    }

    /// The relay set this host has, if any, ends now and is let go.
    private func retire() {
        for token in enrollmentConnections.values { token.revoke() }
        enrollmentConnections.removeAll()
        guard let set else { return }
        self.set = nil
        pump = nil
        relaysUp = 0
        relayCount = 0
        dialled = []
        relayHealth = []
        set.shut()
    }

    /// Recovers the link from its files. The former transport ends first,
    /// whatever the recovery finds; the epoch moves; what waited is
    /// dropped. Relays are dialled only when the recovery ended `ready`
    /// with no failed save on the way, and only for something to hear.
    ///
    /// Returns the link as it was recovered, before anything this host
    /// does with it (nil when the recovery did not end usable). A caller
    /// that recovers in order to learn what its own failed save did reads
    /// this value and nothing later: the recovery writes none of the kept
    /// sends (`flush` is a separate step, taken by the tick and by the
    /// channel's send), and what the recovery's own effects do comes after
    /// the value was taken.
    @discardableResult
    private func revive() -> AssistantLink? {
        retire()
        epoch += 1
        revokeRequests { _, _ in true }
        recoverSoon = false
        waiting = []
        interrupted = []
        intake = LinkIntake()
        known = [:]
        machine = nil
        authority = nil
        secret = nil
        // The number of the open offer is memory of the link that ends
        // here. The code the files hold now may be the one that number
        // was given for, or a newer one whose save reported a failure
        // after it took effect (nobody was given that code): which, the
        // files do not say. So no surface is told that its code is still
        // the open one; a code that is still good stays good until it is
        // used, runs out or is replaced.
        openOffer = 0
        // This assistant's own reset was cut off (a crash, a power cut): it
        // is finished first. Asked whenever the key is read, so a key that
        // could not be read at the start does not let the old phones in.
        let stored = keys.load()
        var cutOff = false
        if case .value(let key) = stored { cutOff = publisher?.resetWasCutOff(key.publicKey) == true }
        // Until it is done this assistant connects to no phone.
        if computerWasReset || cutOff {
            if carriers?.resetWithComputer(self) != true { pause = .failedSave }
            return nil
        }
        let failures = disk.failedSaves
        let key: LinkSecretKey
        switch stored {
        case .absent:
            pause = .noKey
            return nil
        case .unreadable:
            pause = .keyUnreadable
            return nil
        case .value(let value):
            key = value
        }
        secret = key
        guard relayAddresses() != nil else {
            pause = .relaysUnreadable
            return nil
        }
        refreshMembership(key: key.publicKey)
        let scope = PhoneAuthorityScope(source: membership, key: key.publicKey)
        authority = scope
        scope.begin()
        defer { scope.end() }
        let storage = PhoneLinkStorage(disk: disk, publisher: publisher, publicKey: key.publicKey,
                                       observer: membership == nil ? nil : scope)
        var link = AssistantLink(assistant: key.publicKey, storage: storage, authority: { scope.resolve() })
        var receiptsAbsent = false
        if case .absent = disk.read(LinkFile.receipts.rawValue) { receiptsAbsent = true }
        // Receipt recovery before anything else (plan §4.7 item 11): every
        // unsettled item's carrier is looked up in the assistant's stores.
        let lookups = link.beginRecovery()
        let recoveredKeys = Set(link.devices.map { $0.key.hex })
        interrupted = Set(link.delegatedAssociations.map { $0.device.hex }).subtracting(recoveredKeys)
        // (0.2.80, C.0) Phones without their receipts document lose the
        // continuity of their numbering: recorded before the empty document
        // `finishRecovery` writes replaces that evidence. A record that
        // cannot be written leaves the link paused, the receipts document
        // still absent, and the next tick tries again.
        if receiptsAbsent, link.currentPhase == .recovering, !link.devices.isEmpty, !noteLostContinuity(link, key: key) {
            pause = .failedSave
            return nil
        }
        let results = lookups.map { ($0.receipt, carriers?.lookupPhoneCarrier(id: $0.carrierID) ?? LookupResult.unreadable) }
        let effects = link.finishRecovery(results, now: clock.now(), entropy: &entropy)
        machine = link
        guard link.currentPhase == .ready else {
            if case .paused(let file) = link.currentPhase { pause = .file(file) } else { pause = .failedSave }
            return nil
        }
        guard disk.failedSaves == failures else {
            pause = .failedSave
            return nil
        }
        pause = nil
        failuresSeen = failures
        recoveries += 1
        // (Stage S11) The supervisor's files, read again with the link's.
        delivery.load()
        guard retireRemoved() else { return nil }
        guard let ready = machine else { return nil }
        bindKept(to: ready)
        plug()
        run(effects)
        return ready
    }

    /// In the step of a recovery that ended usable, from the link as
    /// recovered: the send whose outcome was not known is decided (written:
    /// nothing to do; not written: it goes first among what is kept), and
    /// every text kept while the files were not known learns what it is
    /// for. Memory only; nothing is written here.
    private func bindKept(to link: AssistantLink) {
        let scope = self.scope(link)
        for index in held.indices where held[index].scope == nil { held[index].scope = scope }
        guard let pending = undetermined else { return }
        undetermined = nil
        if !wasWritten(since: pending.counters, in: link) {
            held.insert(Kept(text: pending.text, role: pending.role, only: pending.only, scope: pending.scope, typedOn: pending.typedOn,
                             supervised: pending.supervised, devices: pending.devices), at: 0)
        } else if pending.supervised {
            // (Stage S11) Written: supervised from the link as recovered
            // (the recovery writes nothing, so the counters that moved are
            // this text's).
            superviseWritten(pending.text, mid: nil, before: pending.counters, in: link, rumors: [])
        }
    }

    /// The relay addresses of the file; nil when the file cannot be read.
    private func relayAddresses() -> [String]? {
        switch disk.loadRelays() {
        case .absent: return []
        case .unreadable: return nil
        case .value(let list): return list
        }
    }

    /// Whether there is something to hear: a paired phone, an open
    /// pairing, or a phone that was removed on the computer and is still
    /// told so when it is heard (stage S6: 30 days from its removal).
    private func hasSomethingToHear(_ link: AssistantLink) -> Bool {
        let now = clock.now()
        return !link.devices.isEmpty || link.pairingIsOpen(now: now) || link.hasRemovedToTell(now: now)
    }

    /// Makes the relay set when there is something to hear and none yet.
    /// Lazy start: with nothing paired, no pairing open and no removed
    /// phone left to tell, no relay is dialled.
    private func plug(enrollmentRelays: [String]? = nil) {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard set == nil, pause == nil, let secret, let link = machine else { return }
        guard enrollmentRelays != nil || hasSomethingToHear(link) else { return }
        // (Stage S11) The list, then the addresses it keeps for phones that
        // were told them (an announced change not acknowledged yet, a
        // removed phone still to be told).
        let addresses = enrollmentRelays ?? dialledAddresses()
        let endpoints = addresses.compactMap(configuration.endpoint)
        guard !endpoints.isEmpty else { return }
        dialled = addresses
        dialledEndpoints = endpoints.map(\.text)
        let made = RelaySet(endpoints: endpoints, identity: secret, loop: loop, timing: configuration.timing, clock: clock)
        set = made
        relaysUp = 0
        relayCount = endpoints.count
        setsMade += 1
        pump = Task { [weak self] in
            while let received = await made.nextReceived() {
                await self?.take(received.event, from: made, route: received.route)
            }
        }
        made.start()
    }

    // MARK: What is known

    private var filesKnown: Bool {
        machine?.currentPhase == .ready && disk.failedSaves == failuresSeen
    }

    /// Called after every call into the link and between the effects of
    /// one: when the files are not known any more, the transport ends now.
    private func suspendIfUnknown() {
        guard pause == nil, !filesKnown else { return }
        pause = .failedSave
        if case .paused(let file)? = machine?.currentPhase { pause = .file(file) }
        epoch += 1
        revokeRequests { _, _ in true }
        intake = LinkIntake()
        retire()
    }

    /// Asked at every entry and before every piece of work: the files are
    /// known **now**. (When they are not, the relay set is gone when this
    /// returns.)
    private func usable() -> Bool {
        suspendIfUnknown()
        return pause == nil
    }

    // MARK: Outgoing: the channel

    /// A text for the app chat: appended to the outgoing log for every
    /// paired phone. It returns when the text is in the log's file, or is
    /// kept by this host to be written as soon as the files are known
    /// again, or was refused for good (stopped, another chat id, no phone
    /// paired, the link's own no) and counted. It never throws: see the
    /// type's comment.
    func sendText(chatId: String, text: String) async throws {
        do {
            guard chatId == Self.chatId else { throw PhoneLinkRefusal.address }
            // (Stage S11) Everything the channel is handed is
            // Briglia-initiated, but a reply to a phone's message (the
            // assistant says so around the send): only the former is
            // supervised and may fall back to Telegram.
            try deliver(text, role: .assistant, only: nil, supervised: !PhoneDelivery.answeringPhone)
        } catch {
            refusedSends += 1
        }
    }

    /// Posts a text, or keeps it. Taken: done. Not known: `post` kept it
    /// to be decided. Refused because the files are not known, or because
    /// a save failed and nothing was written: kept here, in order, with
    /// what it is for (`Scope`), and written by a later `flush`. So is a
    /// text for a phone that cannot be checked now (`phones`). A text
    /// never overtakes one that is kept: what is kept is tried first, and
    /// while any of it stays the new text joins it. What is kept is memory:
    /// at most 64 texts enter through `keep` (the oldest gives way and is
    /// counted); the one send whose outcome was not known joins in front
    /// of them without displacing any (`bindKept`), and a text for every
    /// phone is narrowed to the phones it was kept for when the phones
    /// changed meanwhile, one entry for all of them (`flush`). If the process ends first the phone does not
    /// get the text; whether the assistant's history has it is the
    /// caller's matter (a reply and a mid-turn answer are appended there
    /// before they are sent; a notice is not).
    private func deliver(_ text: String, role: LinkEnvelope.Role, only: LinkPublicKey?, supervised: Bool = false) throws {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        let clear = !hasKept || flush()
        // What the text is for, looked at before the try (a failed try
        // that wrote nothing leaves it as it is).
        let scope = usable() ? machine.map { self.scope($0) } : nil
        let waits = scope != nil && machine.map { !phones($0).unchecked.isEmpty } == true
        if hasKept || waits {
            keep(Kept(text: text, role: role, only: only, scope: scope, supervised: supervised))
            // The phones that can be checked get it now.
            if clear, waits { flush() }
            return
        }
        switch post(text, role: role, only: only, supervised: supervised) {
        case .taken, .unknown:
            return
        case .refused(.filesNotKnown), .refused(.storage):
            keep(Kept(text: text, role: role, only: only, scope: scope, supervised: supervised))
        case .refused(let why):
            throw why
        }
    }

    /// Restart announcements use the old ambient address. As for an
    /// ordinary channel send, only recovery can bind an unknown audience.
    func announceUpdate(_ text: String) {
        guard started else { return }
        if usable(), let link = machine, !self.phones(link).unchecked.isEmpty {
            keep(Kept(text: text, role: .assistant, only: nil, scope: self.scope(link), update: .ambient))
            return
        }
        guard let phones = pairedPhones(), let link = assistantPublicKeyHex else {
            keep(Kept(text: text, role: .assistant, only: nil, scope: nil, update: .ambient))
            return
        }
        let epoch = PhoneLinkEpoch.read()
        let wipe = snapshot().wipeGeneration
        for phone in phones where !phone.updatesUI {
            _ = postUpdate(text, to: .phone(phone, link: link, epoch: epoch, wipe: wipe))
        }
    }

    /// Proven non-writes stay with their retry owner, either the intent
    /// or the bounded FIFO. An ambiguous save never enters either retry.
    func postUpdate(_ text: String, to authority: UpgradeAuthority, availability: Bool = false,
                    durableResult: Bool = false) -> PhoneLinkOutcome {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard started else { return .refused(.stopped) }
        if hasKept { flush() }
        let scope = usable() ? machine.map { self.scope($0) } : nil
        if scope != nil {
            switch updateRecipientState(authority) {
            case .absent: return .refused(.noPhone)
            case .notKnown:
                if durableResult { return .refused(.filesNotKnown) }
                guard let link = machine, !phones(link).unchecked.isEmpty else { return .refused(.noPhone) }
            case .value(let phone):
                guard !hasKept else { break }
                let result = post(text, only: phone.key, keepUndetermined: false, supervised: false)
                if durableResult { return result }
                switch result {
                case .refused(.filesNotKnown), .refused(.storage): break
                default: return result
                }
            }
        }
        // A result has its own durable retry owner. Never keep a second
        // copy in memory, and never retry an ambiguous post (returned above).
        if durableResult { return .refused(.filesNotKnown) }
        keep(Kept(text: text, role: .assistant, only: nil, scope: scope,
                  update: .recipient(authority, availability: availability)))
        return .taken
    }

    private var hasKept: Bool { !held.isEmpty || undetermined != nil }

    private func keep(_ item: Kept) {
        if held.count >= Self.maximumHeldSends {
            held.removeFirst()
            lostSends += 1
        }
        held.append(item)
        // (A phone that only cannot be checked needs no recovery: the next
        // tick asks again.)
        if !usable() || machine.map({ phones($0).unchecked.isEmpty }) != false { recoverSoon = true }
    }

    func sendPhoto(chatId: String, imageData: Data, caption: String?, mimeType: String) async throws {
        try await sendFile(chatId: chatId, data: imageData, name: nil, caption: caption, mimeType: mimeType, fileClass: .photo)
    }

    func sendDocument(chatId: String, documentData: Data, filename: String, caption: String?, mimeType: String) async throws {
        try await sendFile(chatId: chatId, data: documentData, name: filename, caption: caption, mimeType: mimeType, fileClass: .file)
    }

    /// Why a file was not sent to the app chat (stage S10). The phone is
    /// told too: `sendFile` posts a notice before it throws.
    enum FileRefusal: Error, Equatable, CustomStringConvertible {
        case tooLarge
        case noHost
        case notNow
        var description: String {
            switch self {
            case .tooLarge: return "the file is larger than 50 MB, the limit for the phone app"
            case .noHost: return "no file host accepted it, and files over 256 KB cannot go through the relays; add a file host of your own with `briglia phone blobs add https://…`"
            case .notNow: return "the phone link cannot send files right now"
            }
        }
    }

    /// A file for the app chat (stage S10, plan §6.1): checked against the
    /// cap, encrypted with a fresh key, stored and recorded, uploaded to
    /// two hosts (or sent through the relays when no host takes it and it
    /// is 256 KB or less), then posted as one entry for every paired
    /// phone. A caption follows as a text. When it cannot be sent the
    /// phones are told why and the call throws.
    private func sendFile(
        chatId: String, data: Data, name: String?, caption: String?, mimeType: String, fileClass: LinkEnvelope.FileClass
    ) async throws {
        guard chatId == Self.chatId else { throw PhoneLinkRefusal.address }
        guard started else { throw PhoneLinkRefusal.stopped }
        let label = name ?? "the photo"
        func refuse(_ why: FileRefusal) throws -> Never {
            refusedSends += 1
            try? deliver("⚠️ I couldn't send \(label) to the app: \(why).", role: .notice, only: nil)
            throw why
        }
        guard data.count <= BlossomClient.maximumFileBytes else { try refuse(.tooLarge) }
        await waitUntilChecked()
        guard usable(), let link = machine, !link.devices.isEmpty, let hosts = blobHosts else { try refuse(.notNow) }
        // (Codex S10 round 1, R1.) Who the file is for is fixed now, before
        // the upload: the phones paired now, in this wipe generation. After
        // the upload the entry, its caption and a notice that names it go
        // only to those of them still paired under the same pairing, and
        // to none after a wipe.
        let scope = self.scope(link)
        func tell(_ text: String, role: LinkEnvelope.Role) {
            let decision = authority
            decision?.begin()
            defer { decision?.end() }
            guard usable(), let now = machine else { return }
            let (allowed, unchecked) = phones(now)
            let still = scope.still(in: now) + unchecked.filter(scope.names).map(\.key)
            if !still.isEmpty, still.count == allowed.count + unchecked.count {
                try? deliver(text, role: role, only: nil)
            } else {
                for key in still { try? deliver(text, role: role, only: key) }
            }
        }
        func refuseAfterUpload(_ why: FileRefusal) throws -> Never {
            refusedSends += 1
            tell("⚠️ I couldn't send \(label) to the app: \(why).", role: .notice)
            throw why
        }
        let sealed: BlobCipher.Sealed
        do {
            sealed = try BlobCipher.seal([UInt8](data), entropy: &entropy)
        } catch {
            try refuse(.notNow)
        }
        let mid = LinkHex.encode(entropy.nextBytes(8))
        let mine = epoch
        var client = blobClient
        client.permission = uploadPermission(scope.still(in: link))
        let sent = await blobs.send(sealed, mid: mid, hosts: hosts, client: client, now: { self.clock.now().milliseconds })
        await waitUntilChecked()
        let decision = authority
        decision?.begin()
        defer { decision?.end() }
        let body: LinkEnvelope.Body
        switch sent {
        case .failure(.noHost): try refuseAfterUpload(.noHost)
        case .failure(.storage): try refuseAfterUpload(.notNow)
        case .success(.uploaded(let urls)):
            body = .file(BlobCipher.description(of: sealed, url: urls[0], fallbackURLs: Array(urls.dropFirst()), mimeType: mimeType))
        case .success(.inline):
            body = .inlineFile(BlobCipher.description(of: sealed, url: DirectMessage.inlineURL, mimeType: mimeType), BlobCipher.base64(sealed.stored))
        }
        // The link may have changed while the file was uploaded. (Whatever
        // is not posted leaves its record: the tick deletes what reached a
        // host, since no entry holds it.)
        guard started, mine == epoch else { try refuseAfterUpload(.notNow) }
        guard !hasKept || flush(), usable(), var current = machine else { try refuseAfterUpload(.notNow) }
        let recipients = scope.still(in: current)
        guard !recipients.isEmpty else {
            outdatedSends += 1
            try refuseAfterUpload(.notNow)
        }
        // Every phone paired now is one it was for: the entry is for every
        // phone, as before. Otherwise it is for exactly those.
        let everyone = recipients.count == current.devices.count
        let failuresBefore = disk.failedSaves
        do {
            let effects = try current.post(
                body, role: .assistant, to: everyone ? .everyDevice : .devices(recipients), now: clock.now(), entropy: &entropy,
                messageID: mid, fileName: name.map(Self.wireFileName), fileClass: fileClass)
            machine = current
            run(effects)
        } catch {
            machine = current
            if disk.failedSaves != failuresBefore { recoverSoon = true }
            try refuseAfterUpload(.notNow)
        }
        filesSent += 1
        if case .inlineFile = body { filesInline += 1 }
        if let caption, !caption.isEmpty { tell(caption, role: .assistant) }
    }

    /// A name the `name` tag may carry: the last path component, control
    /// characters removed, at most 255 bytes.
    static func wireFileName(_ name: String) -> String {
        let last = name.split(separator: "/").last.map(String.init) ?? name
        var out = String(String.UnicodeScalarView(last.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f }))
        while out.utf8.count > LinkEnvelope.maximumFileNameBytes { out.removeLast() }
        return out.isEmpty ? "file" : out
    }

    /// Each paired phone's outgoing counter: a new entry moves the counter
    /// of every phone it is for, in the entry's own commit. (Read from the
    /// records: an inherited phone's too while it cannot be checked.)
    private func counters(_ link: AssistantLink) -> [String: Int64] {
        var out: [String: Int64] = [:]
        for device in link.devices + link.delegatedDevices { out[device.key.hex] = device.counter }
        return out
    }

    /// Whether an entry for the phones of `before` was written, read from
    /// the recovered link: one of them has a higher counter (or none of
    /// them is paired any more, and nothing is owed).
    private func wasWritten(since before: [String: Int64], in link: AssistantLink) -> Bool {
        let now = counters(link)
        let still = before.filter { now[$0.key] != nil }
        if still.isEmpty { return true }
        return still.contains { (now[$0.key] ?? 0) > $0.value }
    }

    /// Appends a text to the outgoing log. `only`: for that phone alone.
    @discardableResult
    ///
    /// `keepUndetermined` false (a durable notice, whose caller retries
    /// it): a save whose outcome could not be read back does not leave the
    /// text with this host to be decided later; it is answered `.unknown`
    /// and is the caller's.
    func post(
        _ text: String, role: LinkEnvelope.Role = .assistant, only: LinkPublicKey? = nil, typedOn: LinkPublicKey? = nil,
        keepUndetermined: Bool = true, supervised: Bool = false, devices: [LinkPublicKey]? = nil
    ) -> PhoneLinkOutcome {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard started else { return .refused(.stopped) }
        guard usable(), var link = machine else { return .refused(.filesNotKnown) }
        let before = counters(link)
        let unchecked = phones(link).unchecked
        let scope = self.scope(link)
        // One of its phones cannot be checked now. Not "no phone": the
        // caller keeps the text.
        if !unchecked.isEmpty {
            let named = only.map { [$0] } ?? devices
            guard let named, !unchecked.contains(where: { named.contains($0.key) }) else { return .refused(.filesNotKnown) }
        }
        // A text for every phone with no phone paired (a reply to a phone
        // that was removed while its turn ran): refused for good and said,
        // not taken. The link writes no entry for nobody; nothing is kept
        // for a phone that may be paired later.
        if only == nil, link.devices.isEmpty { return .refused(.noPhone) }
        if let devices, devices.isEmpty { return .refused(.noPhone) }
        // (Stage S11) A supervised text's entry gets an id of the host's,
        // the id of its record.
        let chosen = supervised ? LinkHex.encode(entropy.nextBytes(8)) : nil
        do {
            let effects = try link.post(
                .chat(text), role: role, typedOn: typedOn, to: only.map { .only($0) } ?? devices.map { .devices($0) } ?? .everyDevice, now: clock.now(),
                entropy: &entropy, messageID: chosen)
            machine = link
            if supervised {
                // The entry is committed; its record follows (a crash in
                // between leaves this text unsupervised: the phone's copy
                // is unaffected).
                let rumors = effects.compactMap { effect -> String? in
                    if case .transmit(let transmission) = effect { return transmission.rumor.id }
                    return nil
                }
                superviseWritten(text, mid: chosen, before: before, in: link, rumors: rumors)
            }
            // The entry is committed (its file is the commit). If the save
            // of the counters after it reported a failure, `run` ends the
            // transport and the recovery transmits the entry from the file.
            run(effects)
            return .taken
        } catch {
            machine = link
            // No save reported a failure: the link said no without writing.
            guard disk.failedSaves != failuresSeen else { return .refused(.link(error as? LinkFailure ?? .notReady)) }
            // A save reported a failure and may have replaced the file:
            // the files are read back. The answer is read from the link
            // as recovered and from nothing later: the recovery writes
            // none of the kept sends, whose entries would move the same
            // counters.
            guard let recovered = revive() else {
                if keepUndetermined { undetermined = (text, role, only, before, scope, typedOn, supervised, devices) }
                return .unknown
            }
            guard wasWritten(since: before, in: recovered) else { return .refused(.storage) }
            // (Codex S11 round 2, R2-3) Written (read back): a supervised
            // text gets its one record now, from the link as recovered (the
            // recovery writes nothing, so the counters that moved are this
            // text's; no relay rumor is known here, so only the 10-minute
            // rule applies, as for an undetermined send found written).
            if supervised { superviseWritten(text, mid: chosen, before: before, in: recovered, rumors: []) }
            return .taken
        }
    }

    /// Writes what was kept, one text at a time and in order, each after
    /// its own look at the files (`post`) and at what it was kept for: a
    /// text kept before a wipe is not written after it, and a text for
    /// every phone is written only for the phones that were paired when
    /// it was kept (a phone paired since gets nothing from before its
    /// pairing). The first that cannot be written ends the pass and stays
    /// (false). What is for a phone that cannot be checked now stays in its
    /// place, and what is for the others passes it.
    /// Called by the tick and by the channel's send; never by a recovery.
    @discardableResult
    private func flush() -> Bool {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        var index = 0
        // (Not re-entered: `post` recovers without writing what is kept.)
        while usable(), index < held.count, let link = machine {
            let next = held.remove(at: index)
            guard let scope = next.scope else {
                // (Not reached: a recovery that ended usable said what
                // every kept text is for. It waits for one.)
                held.insert(next, at: index)
                recoverSoon = true
                return false
            }
            guard scope.wipe == link.wipeGeneration else {
                outdatedSends += 1
                continue
            }
            let (paired, unchecked) = phones(link)
            if let sender = next.typedOn, scope.delegated.contains(sender.hex), !(paired + unchecked).contains(where: {
                $0.key == sender && scope.names($0)
            }) {
                outdatedSends += 1
                continue
            }
            let meant = paired.filter(scope.names)
            let waiting = unchecked.filter(scope.names)
            if let update = next.update {
                switch update {
                case .ambient:
                    guard let identity = assistantPublicKeyHex else { continue }
                    let epoch = PhoneLinkEpoch.read()
                    let entries = (meant + waiting).filter { !$0.updatesUI }.map { phone -> Kept in
                        var entry = next
                        entry.update = .recipient(.phone(phone, link: identity, epoch: epoch, wipe: scope.wipe), availability: false)
                        return entry
                    }
                    held.insert(contentsOf: entries, at: index)
                case .recipient(let authority, let availability):
                    guard !(availability && HostUpdates.shared.current.managed) else { continue }
                    let recipient = updateRecipientState(authority)
                    if case .notKnown = recipient, !waiting.isEmpty {
                        held.insert(next, at: index)
                        index += 1
                        continue
                    }
                    guard let device = recipient.value, meant.contains(where: { $0.key.hex == device.key.hex }) else { continue }
                    switch post(next.text, only: device.key, keepUndetermined: false, supervised: false) {
                    case .refused(.filesNotKnown), .refused(.storage):
                        held.insert(next, at: index)
                        recoverSoon = true
                        return false
                    case .refused: lostSends += 1
                    case .taken, .unknown: break
                    }
                }
                continue
            }
            let later = waiting.filter { next.isFor($0.key) }
            if !later.isEmpty {
                let now = meant.filter { next.isFor($0.key) }
                guard !now.isEmpty else {
                    held.insert(next, at: index)
                    index += 1
                    continue
                }
                // One entry for these now, the rest later. Supervised once,
                // with the entry that is written first.
                var first = next, rest = next
                first.devices = now.map(\.key)
                rest.devices = later.map(\.key)
                rest.supervised = false
                held.insert(contentsOf: [first, rest], at: index)
                continue
            }
            if let only = next.only {
                guard meant.contains(where: { LinkText.same($0.key.hex, only.hex) }) else {
                    outdatedSends += 1
                    continue
                }
            } else if let devices = next.devices {
                // (R3) Already narrowed: those of its phones still meant.
                let still = devices.filter { key in meant.contains { LinkText.same($0.key.hex, key.hex) } }
                guard !still.isEmpty else {
                    outdatedSends += 1
                    continue
                }
                if still.count != devices.count {
                    var narrowed = next
                    narrowed.devices = still
                    held.insert(narrowed, at: index)
                    continue
                }
            } else if meant.count != paired.count + unchecked.count {
                // (Codex S11 round 1, R3) The phones it was for, not the
                // phones paired since: ONE text for those phones (one
                // entry, one id; supervised as one message).
                guard !meant.isEmpty else {
                    outdatedSends += 1
                    continue
                }
                var narrowed = next
                narrowed.devices = meant.map(\.key)
                held.insert(narrowed, at: index)
                continue
            }
            switch post(next.text, role: next.role, only: next.only, typedOn: next.typedOn, supervised: next.supervised, devices: next.devices) {
            case .taken, .unknown:
                continue
            case .refused(.filesNotKnown), .refused(.storage):
                held.insert(next, at: index)
                recoverSoon = true
                return false
            case .refused:
                // The link's own no.
                lostSends += 1
            }
        }
        return usable()
    }

    // MARK: Pairing, removal, wipe (no command in front of them in S5a)

    /// Internal enrollment boundary. The owner of a provisioned extra
    /// issues only against its existing key. The caller must pass the
    /// current intent again at publication. Neither path logs an offer.
    func issueGrant(_ association: LinkAssociation, name: String, defaultRelays: [String],
                    current: () -> Bool) -> Result<PairingOffer, PhoneLinkRefusal> {
        guard grantTransition == nil, started, usable(), var link = machine, let scope = authority,
              carriers?.phonePairingIsAdmitted == true, current() else { return .failure(.filesNotKnown) }
        scope.begin()
        defer { scope.end() }
        guard let view = scope.view(issuing: association, canBind: link.delegatedAssociations.isEmpty),
              view.authority.allows(association), let saved = relayAddresses() else { return .failure(.filesNotKnown) }
        let relays = saved.isEmpty ? defaultRelays : saved
        guard !relays.isEmpty, relays.allSatisfy({ configuration.endpoint($0) != nil }) else { return .failure(.relays) }
        if saved.isEmpty {
            guard link.devices.isEmpty, link.delegatedAssociations.isEmpty else { return .failure(.relays) }
            do { try disk.saveRelays(relays) } catch { suspendIfUnknown(); return .failure(.storage) }
        }
        guard current() else { return .failure(.offer) }
        do {
            let offer = try Self.issueGrant(&link, association, relays: relays, name: name, now: clock.now(), entropy: &entropy)
            machine = link
            openOffer = 0
            guard usable(), current(), link.canPublish(offer, for: association, now: clock.now()) else {
                cancelPairingOffer()
                return .failure(.offer)
            }
            plug()
            return .success(offer)
        } catch {
            machine = link
            suspendIfUnknown()
            return .failure(pause == nil ? .offer : .storage)
        }
    }

    /// Only enqueue to the authenticated caller here. No I/O or suspension
    /// in the handoff. A retry or a delayed delivery must re-enter here.
    func publishGrant(_ offer: PairingOffer, for association: LinkAssociation,
                      current: () -> Bool, enqueue: (PairingOffer) -> Void) -> Bool {
        guard started, usable(), let scope = authority else { return false }
        scope.begin()
        defer { scope.end() }
        guard scope.view()?.authority.allows(association) == true, current(),
              started, usable(), authority === scope, let link = machine,
              carriers?.phonePairingIsAdmitted == true, let saved = relayAddresses(), saved.count == offer.relays.count,
              saved.compactMap({ configuration.endpoint($0)?.text }) == offer.relays else { return false }
        return Self.publishGrant(link, offer, for: association, now: clock.now(), current: current, enqueue: enqueue)
    }

    nonisolated static func issueGrant(_ link: inout AssistantLink, _ association: LinkAssociation, relays: [String],
                                       name: String, now: LinkTime, entropy: inout SystemEntropy) throws -> PairingOffer {
        try link.startDelegatedPairing(association, relays: relays, name: name, now: now, entropy: &entropy)
    }

    nonisolated static func publishGrant(_ link: AssistantLink, _ offer: PairingOffer, for association: LinkAssociation,
                                         now: LinkTime, current: () -> Bool, enqueue: (PairingOffer) -> Void) -> Bool {
        guard current(), link.canPublish(offer, for: association, now: now) else { return false }
        enqueue(offer)
        return true
    }

    /// Quarantine on uncertainty. Only a journalled retirement of the
    /// exact main pairing can consume the local pairing and issue a farewell.
    private func retireRemoved() -> Bool {
        guard var link = machine, !link.delegatedAssociations.isEmpty,
              let view = authority?.view() else { return true }
        let now = clock.now()
        var effects: [AssistantEffect] = []
        for association in link.delegatedAssociations {
            guard let erase = view.removal(association, now: now) else { continue }
            do {
                effects += try link.unpair(association.device, erase: erase, now: now)
                machine = link
            } catch {
                machine = link
                suspendIfUnknown()
                recoverSoon = true
                return false
            }
        }
        if !effects.isEmpty {
            guard usable() else { return false }
            reconcile()
            plug()
            run(effects)
        }
        return usable()
    }

    /// Opens a pairing and returns the code a phone scans.
    ///
    /// Nothing is written for an offer that cannot be made at all: the
    /// addresses and the name are tried on a dry offer first. The first
    /// offer creates the assistant's key, saved before anything else (the
    /// key store is read again first: "no key" is what it said at the last
    /// recovery). The relay addresses are saved before the pairing is
    /// opened, and only while no phone is paired: a paired phone was told
    /// the saved addresses, and telling it others is stage S6.
    ///
    /// A failure means that no new usable offer was returned. It does not
    /// mean that nothing was written (the key, the relay list, or a
    /// pairing whose code nobody was given may be there after a save that
    /// reported a failure), nor that an earlier offer has ended. Asking
    /// again is always safe (a new offer ends the former one).
    func pairingOffer(relays: [String], name: String) -> Result<String, PhoneLinkRefusal> {
        guard grantTransition == nil else { return .failure(.busy) }
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard started else { return .failure(.stopped) }
        guard relays.allSatisfy({ configuration.endpoint($0) != nil }) else { return .failure(.relays) }
        var probe = SystemEntropy()
        guard let dry = try? PairingOffer(
            assistant: secret?.publicKey ?? LinkSecretKey.generate(entropy: &probe).publicKey, relays: relays,
            secret: [UInt8](repeating: 0, count: PairingOffer.secretBytes), name: name,
            expiresAt: clock.now().seconds + PairingOffer.lifetimeSeconds), (try? dry.payload()) != nil
        else { return .failure(.offer) }
        if pause == .noKey {
            switch keys.load() {
            case .unreadable:
                return .failure(.filesNotKnown)
            case .value:
                break
            case .absent:
                var source = SystemEntropy()
                let key = LinkSecretKey.generate(entropy: &source)
                // (0.2.80, C.0) A new key adopts no orphaned pairing: phones
                // listed in the pairing file paired with a key that is
                // missing and can never reach this one. Only the pairing
                // file decides (listing a phone, or unreadable): damage to
                // another link file is diagnosed as usual once the link runs.
                guard pairingFileListsPhones(key.publicKey) == false else { return .failure(.orphanedFiles) }
                guard (try? keys.save(key)) != nil else { return .failure(.storage) }
            }
            revive()
        }
        guard usable(), let before = machine, let saved = relayAddresses() else { return .failure(.filesNotKnown) }
        let moved = saved != relays
        if moved {
            guard before.devices.isEmpty, before.delegatedAssociations.isEmpty else { return .failure(.relays) }
            // (Stage S11; plan §29 row 22, Codex S6) A removed phone that
            // is still told so was told the saved addresses: those the new
            // list drops are kept for it.
            guard keepForFarewells(dropping: saved.filter { !relays.contains($0) }, in: before) else { return .failure(.storage) }
            guard (try? disk.saveRelays(relays)) != nil else {
                // (The disk counted the failure: the next look recovers.)
                suspendIfUnknown()
                return .failure(.storage)
            }
        }
        guard usable(), var link = machine, let secret else { return .failure(.filesNotKnown) }
        let code: [UInt8]
        do {
            code = try link.startPairing(now: clock.now(), entropy: &entropy)
            machine = link
        } catch {
            machine = link
            guard disk.failedSaves != failuresSeen else { return .failure(.link(error as? LinkFailure ?? .notReady)) }
            suspendIfUnknown()
            return .failure(.storage)
        }
        guard usable() else { return .failure(.filesNotKnown) }
        guard let offer = try? PairingOffer(
            assistant: secret.publicKey, relays: relays, secret: code, name: name,
            expiresAt: clock.now().seconds + PairingOffer.lifetimeSeconds), let payload = try? offer.payload()
        else { return .failure(.offer) }
        // The relay set follows the addresses just saved.
        if moved { retire() }
        plug()
        offers += 1
        openOffer = Self.nextOfferNumber()
        openOfferExpires = offer.expiresAt
        return .success(payload)
    }

    /// A pairing code with the relay addresses this assistant uses: the
    /// saved ones while a phone is paired (it was told those), otherwise
    /// `defaultRelays` (stage S6).
    func pairingOffer(name: String, defaultRelays: [String]) -> Result<String, PhoneLinkRefusal> {
        guard started else { return .failure(.stopped) }
        var relays = defaultRelays
        // (Stage S11) Also the user's own list (`briglia phone relays`)
        // when no phone is paired.
        let custom = delivery.relayState?.custom ?? false
        if pause == nil, filesKnown, let link = machine, !link.devices.isEmpty || !link.delegatedAssociations.isEmpty || custom, let saved = relayAddresses(), !saved.isEmpty {
            relays = saved
        }
        return pairingOffer(relays: relays, name: name)
    }

    /// Removes a phone. `erase` ("Remove and erase", for a lost phone):
    /// the farewell also asks the phone to erase its chat of this
    /// assistant; without it the chat stays on the phone. Either way the
    /// phone is told now and again whenever its key is heard during the
    /// next 30 days (the link keeps a record of the removal in its
    /// pairings file, and this host listens for as long as one lasts).
    func unpair(_ device: LinkPublicKey, erase: Bool = false) -> PhoneLinkOutcome {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard started else { return .refused(.stopped) }
        guard usable(), var link = machine else { return .refused(.filesNotKnown) }
        if link.delegatedAssociations.contains(where: { $0.device == device }),
           !link.devices.contains(where: { $0.key == device }) { return .refused(.filesNotKnown) }
        do {
            let effects = try link.unpair(device, erase: erase, now: clock.now())
            machine = link
            // (Codex S11 rounds 1 and 2, R2) The removed phone may still use
            // any address kept now: `upkeepRelays` keeps every kept address
            // as a farewell address for as long as a removed phone is still
            // told (from the link's removal records, at every pass).
            run(effects)
            return .taken
        } catch {
            machine = link
            guard disk.failedSaves != failuresSeen else { return .refused(.link(error as? LinkFailure ?? .notReady)) }
            guard let recovered = revive() else { return .unknown }
            return recovered.devices.contains { LinkText.same($0.key.hex, device.hex) } ? .refused(.storage) : .taken
        }
    }

    /// Raises the wipe generation (`/deleteuserdata`, stage S7). A reported
    /// failure is read back; one that cannot be read back is `unknown` and
    /// may take effect at the next start (plan §25 row 28). A text the
    /// host kept before the wipe is not written after it: `flush` compares
    /// the generation it was kept for with the link's, so a wipe that
    /// failed before its write drops nothing, one that was taken drops
    /// what was kept, and for one that is not known the file decides at
    /// the recovery.
    func wipe() -> PhoneLinkOutcome {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard started else { return .refused(.stopped) }
        guard usable(), var link = machine else { return .refused(.filesNotKnown) }
        // The link refuses a wipe while a handler of its own is alive. A
        // link that was recovered while a text was inside the core knows
        // of no handler, and the core has not returned: the host does.
        guard !draining, waiting.isEmpty else { return .refused(.link(.busy)) }
        let before = link.wipeGeneration
        do {
            let effects = try link.wipe(now: clock.now(), entropy: &entropy)
            machine = link
            // (R3: a copy being made is for the link before the wipe.)
            endMirrors()
            // (Stage S8: nothing admitted before the wipe acts after it.)
            revokeRequests { _, _ in true }
            // (Stage S11) No text of before the wipe falls back after it.
            // (A record that stays because this save fails is of an older
            // generation: `review` drops it.)
            delivery.forgetRecords()
            run(effects)
            return .taken
        } catch {
            machine = link
            guard disk.failedSaves != failuresSeen else { return .refused(.link(error as? LinkFailure ?? .notReady)) }
            guard let recovered = revive() else { return .unknown }
            return recovered.wipeGeneration > before ? .taken : .refused(.storage)
        }
    }

    /// The phones that are paired, read now; nil while the files are not
    /// known (the list in memory is then no evidence).
    func pairedPhones() -> [LinkDevice]? {
        guard started, usable(), let link = machine else { return nil }
        return deciding { link.devices }
    }

    private func restartIdentities(_ devices: [LinkDevice], wipe: Int64) -> [UpgradeAuthority]? {
        guard let identity = assistantPublicKeyHex else { return nil }
        let epoch = PhoneLinkEpoch.read(directory: disk.directory)
        let grant = PhoneGrantEpoch.read()
        guard epoch != PhoneLinkEpoch.unreadableMarker, grant != PhoneLinkEpoch.unreadableMarker else { return nil }
        return devices.filter { !$0.updatesUI }.map {
            .phone($0, link: identity, epoch: epoch, wipe: wipe, switchEpoch: grant)
        }
    }

    func terminalRestartAudience() -> [UpgradeAuthority] {
        let decision = authority
        decision?.begin()
        defer { decision?.end() }
        guard started else { return [] }
        if let devices = pairedPhones(), let link = machine {
            if let current = restartIdentities(devices, wipe: link.wipeGeneration) {
                restartCandidates = current
                return current
            }
        } else if case .bytes(let bytes) = PhoneLinkStorage(disk: disk).load(.pairings),
                  let stored = try? AssistantLink.storedPairings(bytes),
                  let current = restartIdentities(stored.devices.filter { $0.association == nil }, wipe: stored.wipe) {
            return current
        }
        // A cold start with no identity evidence has an empty ceiling.
        // Resolving against the next audience could invite a later pairing.
        return membership == nil ? restartCandidates : []
    }

    /// Ends an open pairing offer (the Cancel of the surface that shows
    /// its code). Nothing else changes. `serial`: only if the open offer is
    /// that one (a surface ends its own code, not a newer one that another
    /// surface made since).
    func cancelPairingOffer(serial: Int? = nil) {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard started, usable(), var link = machine else { return }
        if let serial, serial != openOffer { return }
        link.cancelPairing()
        machine = link
        openOffer = 0
        suspendIfUnknown()
    }

    /// The number of the offer that is open now; 0 when none is, or when
    /// the open one's number is not known: it was made by an earlier
    /// process, or before the link was last recovered from its files. (A
    /// surface that showed that code may still be there: it stops showing
    /// it and says the code is no longer tracked, although the code may
    /// still be good.)
    var openOfferSerial: Int {
        guard started, pause == nil, let link = machine, link.pairingIsOpen(now: clock.now()) else { return 0 }
        return openOffer
    }

    /// When the open offer ends (seconds); nil when none is open or the
    /// open one's number is not known (see `openOfferSerial`).
    var openOfferExpiresAt: Int64? {
        openOfferSerial == 0 ? nil : openOfferExpires
    }

    /// A notice for the phones that are paired now, never for `except`
    /// (a pairing or a removal is told to the others). It is kept with
    /// what it is for, as every kept text of the channel, and written by
    /// the next `flush` (the tick, or the channel's next send, which
    /// writes what is kept first). Nothing is written or transmitted in
    /// this call: the assistant makes it from inside the host's own
    /// handling of a pairing, and a write there would run the host's
    /// effects inside themselves.
    func notifyPhones(_ text: String, except: LinkPublicKey?) {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard started else { return }
        guard usable(), let link = machine else {
            // The files are not known (the removal's own follow-up save
            // reported a failure): who is paired is not known either, so
            // the notice is not kept for whoever the recovery finds. Said.
            lostSends += 1
            return
        }
        let (allowed, unchecked) = phones(link)
        let scope = Scope(link, (allowed, unchecked))
        for device in allowed + unchecked where !LinkText.same(device.key.hex, except?.hex ?? "") {
            if held.count >= Self.maximumHeldSends {
                held.removeFirst()
                lostSends += 1
            }
            held.append(Kept(text: text, role: .notice, only: device.key, scope: scope))
        }
    }

    /// The first assistant's phone link was reset, and this assistant has
    /// not done the same yet.
    private var computerWasReset: Bool { (try? membership?.pendingReset()) != nil }

    /// No key and nothing in progress: as after a reset.
    var hasNoKey: Bool { started && pause == .noKey && grantTransition == nil && !draining }

    /// "Reset phone link" (plan §5.4, stage S6): every pairing, the
    /// outgoing log, the receipts, the relay list and the assistant's key
    /// go. The next pairing makes a new key, so every phone sees another
    /// assistant and starts an empty chat; no phone of before can be heard
    /// again (its wraps are addressed to a key that no longer exists).
    ///
    /// The order is what a crash in the middle is safe under: the pairings
    /// file first (from then on no old phone is paired, so nothing it
    /// resends can be admitted against receipts that are gone), then the
    /// receipts, the outgoing log and the relay list, then the key. A
    /// failure at any step is reported as it is and the reset can be asked
    /// again (`unknown`): what was already removed stays removed. It refuses while a
    /// phone's text is inside the assistant or waits for it (as a wipe
    /// does); it does not need the files to be readable, which is the
    /// point of it for an experiment whose files are damaged.
    ///
    /// The phones are not told: a reset is for "any doubt", and a farewell
    /// would need the relays. Their apps show the assistant as not
    /// reachable. A reset also ends the telling of every removed phone
    /// (their records go with the pairings file): "Remove and erase"
    /// reaches a lost phone only if that phone comes online, inside its 30
    /// days, before a reset. Nothing tells the computer that a phone has
    /// erased its chat, so no surface says that one did.
    func reset() -> PhoneLinkOutcome {
        guard grantTransition == nil else { return .refused(.busy) }
        guard started else { return .refused(.stopped) }
        UpgradeAuthority.publication.lock()
        defer { UpgradeAuthority.publication.unlock() }
        guard !draining, waiting.isEmpty else { return .refused(.busy) }
        let heldLock: ProfileFileLock?
        do { heldLock = try PhoneMainMembership.writer(disk.directory) } catch { return .refused(.busy) }
        defer { heldLock?.release() }
        revokeRequests { _, _ in true }
        // The link in memory ends here, whatever the files turn out to be.
        retire()
        epoch += 1
        intake = LinkIntake()
        lostSends += held.count
        held = []
        undetermined = nil
        known = [:]
        heard = [:]
        machine = nil
        secret = nil
        openOffer = 0
        pause = .failedSave
        recoverSoon = true
        for name in [LinkFile.pairings.rawValue, LinkFile.receipts.rawValue, LinkFile.outbox.rawValue, PhoneLinkDisk.relaysFileName] {
            // (Not a refusal: something may be gone already. The tick
            // recovers from what the files hold; asking again finishes.)
            guard (try? disk.remove(name)) != nil else { return .unknown }
        }
        if membership != nil {
            // Any trace of the old phones would keep this assistant from
            // getting a new phone key (`PhonePhysicalStore.linkFiles`).
            guard (try? disk.remove(PhoneExtraMembership.pinName)) != nil, blobs.wipe() else { return .unknown }
        }
        // (Stage S11) The supervisor's records, the push registrations and
        // the relay state go with the pairings, before the key (a crash
        // after the key leaves no record of the old phones to fall back).
        guard delivery.removeAll() else { return .unknown }
        // (0.2.80) The confirmation record goes with the pairings, and so
        // do the continuity losses this process knows about.
        PhoneLinkLosses.forget(directory: disk.directory)
        sessionConfig = [:]
        guard (try? PhoneLinkConfirmations.remove(directory: disk.directory)) != nil else { return .unknown }
        guard (try? keys.remove()) != nil else { return .unknown }
        if let membership, let done = try? membership.pendingReset() {
            guard (try? membership.noteReset(done)) != nil else { return .unknown }
        }
        resets += 1
        // What the files say now: no key, nothing paired.
        revive()
        if audience != [:] {
            audience = [:]
            restartCandidates = []
            carriers?.phoneAudienceChanged()
        }
        return pause == .noKey ? .taken : .unknown
    }

    // MARK: Lifecycle (stage S7: plan §11.5)

    /// A phone's text is inside the assistant right now. An update's pause
    /// does not report "parked" while this is true, and a wipe waits for
    /// it (with what still waits for the assistant: `isQuietForReplacement`).
    var isHandingOver: Bool { started && handing }

    /// Nothing of a phone is inside the assistant or waits for it: what a
    /// wipe needs before it raises the generation (the link refuses a
    /// wipe while a handler of its own is alive, and the host knows of
    /// handlers the link does not: `wipe()`).
    var isQuietForReplacement: Bool { !started || (!draining && !handing && waiting.isEmpty && requestsInFlight == 0) }

    /// Whether a wipe can be asked for at all: the link runs and its files
    /// are known now, or there is no phone key (nothing is paired; what
    /// files there are is looked at by the wipe itself).
    var canWipeNow: Bool {
        guard started else { return false }
        if pause == .noKey { return true }
        return usable()
    }

    /// Whether a paired phone was heard in the last two minutes of this
    /// run (the library's own notion of "present").
    func isConnected(_ device: LinkPublicKey) -> Bool {
        guard started, let last = heard[device.hex] else { return false }
        if membership != nil {
            guard let link = machine else { return false }
            let now = phones(link)
            guard (now.allowed + now.unchecked).contains(where: { $0.key == device }) else { return false }
        }
        return last.adding(seconds: AssistantLink.presenceSeconds) >= clock.now()
    }

    /// Before this process is replaced by another image (`/restart`,
    /// `/upgrade`: every path that ends in `execv`). In this order:
    ///
    /// 1. what the host kept to send is written into the outgoing log if
    ///    the files allow it (it is memory, and the exec ends memory);
    /// 2. one relay's acceptance is awaited for what is being published,
    ///    for `drainSeconds` at most (plan §11.5: 3 s). With no relay
    ///    connected nothing is waited for: what is in the log is
    ///    transmitted by the next process;
    /// 3. the link is stopped: an admission barrier, and its relay
    ///    connections are closed.
    ///
    /// Nothing durable depends on this function: every save of the link
    /// is complete before it is relied on, so an exec (or a kill) at any
    /// point leaves files the next start recovers from. What it adds is
    /// that a text is not left behind in memory, that the phone gets what
    /// was on its way now and not after the restart, and that the
    /// connections are closed and not left open in the next image.
    func settleBeforeExit(drainSeconds: Double = 3) async {
        guard started else { return }
        if hasKept { await waitUntilChecked() }
        guard started else { return }
        if hasKept, usable() { flush() }
        var drained = true
        if let set, usable() {
            drained = false
            let deadline = ProcessInfo.processInfo.systemUptime + max(0, drainSeconds)
            while true {
                let status = await set.status()
                if status.waiting == 0 {
                    drained = true
                    break
                }
                // (No connection: nothing can be accepted in the time
                // there is.)
                if status.up == 0 || ProcessInfo.processInfo.systemUptime >= deadline { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
                // (A stop from elsewhere meanwhile: nothing left to do.)
                guard started, self.set === set else { break }
            }
        }
        exitDrained = drained
        await stop()
    }

    /// What `/deleteuserdata` asks of a phone link that runs (plan
    /// §11.5): the wipe generation is raised and every device's cutoff set,
    /// in one save, before the caller deletes anything; the outgoing log,
    /// the receipts and the request records follow from that commit (here,
    /// or at the next recovery if the process ends first). Pairings, the
    /// key, the counters and the relay list stay. The phones are told now
    /// and learn it again at their next session, with no time limit.
    ///
    /// With no phone key there is nothing to raise: no phone is paired and
    /// nothing a phone of before sends can be admitted. What files of the
    /// link are there all the same (an earlier experiment's) is dealt with
    /// as the file-only wipe deals with it.
    ///
    /// The outcomes are `wipe()`'s: taken; refused with nothing written
    /// (stopped, the files not known, a text of a phone inside the
    /// assistant, the link's own no, a save that failed and left the file
    /// as it was); not known (the save reported a failure and the files
    /// could not be read back: it may take effect at the next start).
    func wipeForUserData() -> PhoneLinkOutcome {
        guard grantTransition == nil else { return .refused(.busy) }
        guard started else { return .refused(.stopped) }
        let outcome: PhoneLinkOutcome
        if pause == .noKey {
            switch Self.wipeFiles(disk: disk, now: clock.now()) {
            case .nothing, .taken: outcome = .taken
            case .unreadable: outcome = .refused(.filesNotKnown)
            case .failed: outcome = .refused(.storage)
            case .notKnown: outcome = .unknown
            }
        } else {
            outcome = wipe()
        }
        if outcome == .taken { userDataWipes += 1 }
        return outcome
    }

    /// What the file-only wipe found and did.
    enum FileWipe: Equatable {
        /// No file of a phone link is there: nothing was read further,
        /// nothing was written.
        case nothing
        /// The generation is raised in the pairings file. `clean`: the
        /// outgoing log and the receipts of before are gone too; false
        /// when their removal failed (the next recovery of the link
        /// finishes it).
        case taken(clean: Bool)
        /// A file cannot be read, or is not what this build wrote: nothing
        /// was changed. (Never taken for empty.)
        case unreadable(String)
        /// The generation could not be saved: nothing was changed (read
        /// back: the pairings file holds the old generation).
        case failed
        /// The save of the generation reported a failure and the pairings
        /// file could not be read back: the generation may be raised on
        /// disk or not. Not a refusal: what it said takes effect at the
        /// next start if it was saved (S7 correction round 2, Codex R2).
        case notKnown
    }

    /// `/deleteuserdata` when no phone link runs in this process (the
    /// experimental switch is off, or there was no phone key at launch):
    /// **file work only** (plan §11.5). No relay is dialled, no task is
    /// made, and the secret store is not read: the link is opened over the
    /// files with a key made for the occasion, which is used for nothing
    /// (what the link would transmit is dropped here, and nothing the link
    /// stores depends on its own key). When the experiment is switched on
    /// again the phones learn of the wipe at their next session.
    ///
    /// No store of the assistant is asked about the receipts: they go with
    /// the generation, settled or not. That is also why an unsettled
    /// receipt does not hold a wipe back any more (it did in stage S5a):
    /// what a phone sends again under the old generation is refused as
    /// stale, so it cannot be taken a second time.
    static func wipeFiles(disk: PhoneLinkDisk, now: LinkTime) -> FileWipe {
        var present = false
        for file in LinkFile.allCases {
            switch disk.read(file.rawValue) {
            case .absent: continue
            case .unreadable: return .unreadable(file.rawValue)
            case .value: present = true
            }
        }
        guard present else { return .nothing }
        var entropy = SystemEntropy()
        let nobody = LinkSecretKey.generate(entropy: &entropy).publicKey
        func recovered() -> AssistantLink {
            var link = AssistantLink(assistant: nobody, storage: PhoneLinkStorage(disk: disk), authority: { nil })
            var receiptsAbsent = false
            if case .absent = disk.read(LinkFile.receipts.rawValue) { receiptsAbsent = true }
            let lookups = link.beginRecovery()
            // (0.2.80, C.0) Phones without their receipts document lose the
            // continuity of their numbering: recorded, best effort, before
            // this recovery writes an empty one (the wipe that follows
            // restarts the numbering anyway when it is taken).
            if receiptsAbsent, link.currentPhase == .recovering, !link.devices.isEmpty {
                _ = recordLostContinuity(link.devices, wipe: link.wipeGeneration, removingEvidence: [], directory: disk.directory)
            }
            _ = link.finishRecovery(lookups.map { ($0.receipt, LookupResult.unreadable) }, now: now, entropy: &entropy)
            return link
        }
        var link = recovered()
        guard link.currentPhase == .ready else {
            if case .paused(let file) = link.currentPhase { return .unreadable(file.rawValue) }
            return .failed
        }
        let before = link.wipeGeneration
        let failures = disk.failedSaves
        _ = try? link.wipe(now: now, entropy: &entropy)
        // What the files say now, read back: the commit is the generation
        // in the pairings file, whatever the call reported; and a recovery
        // removes what an interrupted wipe left of the log and the receipts.
        let after = recovered()
        guard after.currentPhase == .ready else {
            // Decided by the generation alone, read from the pairings file
            // (another file of the link may not read: one that follows
            // from the generation). If the pairings file itself cannot be
            // read back after the save was tried, the outcome is not known:
            // the save may have replaced the file before it failed. (The
            // probe never saves: with the pairings file alone there is
            // nothing to repair in it, so a pause on it means only that it
            // could not be loaded.)
            var probe = AssistantLink(assistant: nobody, storage: PairingsOnly(disk: disk), authority: { nil })
            _ = probe.beginRecovery()
            if case .paused(.pairings) = probe.currentPhase { return .notKnown }
            return probe.wipeGeneration > before ? .taken(clean: false) : .failed
        }
        guard after.wipeGeneration > before else { return .failed }
        // (Stage S11) The texts under supervision are the user's data too.
        // (Best effort: a record that stays is of an older generation and
        // is dropped, never handed, when a link runs again.)
        _ = try? PhoneSideFiles(directory: disk.directory).remove(PhoneSideFiles.deliveryFileName)
        return .taken(clean: disk.failedSaves == failures)
    }

    /// (0.2.80, C.0) Whether the pairing file, read alone, lists a phone;
    /// nil when it cannot be read. (It does not depend on the key it is
    /// read under.)
    private func pairingFileListsPhones(_ assistant: LinkPublicKey) -> Bool? {
        var probe = AssistantLink(assistant: assistant, storage: PairingsOnly(disk: disk), authority: { nil })
        _ = probe.beginRecovery()
        if case .paused = probe.currentPhase { return nil }
        return !probe.devices.isEmpty || !probe.delegatedAssociations.isEmpty
    }

    /// The pairings file alone, read-only (the file-only wipe reads the
    /// generation through it when another file of the link cannot be read).
    private struct PairingsOnly: LinkStorage {
        let disk: PhoneLinkDisk

        func load(_ file: LinkFile) -> LinkStored {
            guard file == .pairings else { return .absent }
            return PhoneLinkStorage(disk: disk).load(file)
        }

        mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws { throw PhoneLinkDisk.Injected() }
    }

    /// Marks every internet socket this process still has open
    /// close-on-exec, and says how many it marked. Called before `execv`
    /// when a phone link exists in the process: NIO does not open its
    /// sockets close-on-exec, and `execv` keeps the descriptors, so a
    /// relay connection whose close has not finished (a TLS shutdown waits
    /// for the peer) would stay open in the next image, read by nobody,
    /// with the relay still holding a subscription for it. The standard
    /// streams are left alone, and so is everything that is not an IPv4 or
    /// IPv6 socket (files, pipes, the owner socket).
    nonisolated static func markInternetSocketsCloseOnExec() -> Int {
        var marked = 0
        let limit = min(Int(getdtablesize()), 4096)
        guard limit > 3 else { return 0 }
        for descriptor in 3..<Int32(limit) {
            var address = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let named = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
            }
            guard named == 0 else { continue }
            let family = Int32(address.ss_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let flags = fcntl(descriptor, F_GETFD)
            guard flags >= 0, flags & FD_CLOEXEC == 0 else { continue }
            if fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) == 0 { marked += 1 }
        }
        return marked
    }

    // MARK: The removal gate

    /// Whether this link has receipts that can be asked about: it runs
    /// and there is a phone key. Without one the manager does not ask
    /// (`removalGate` would say `unknown`) and applies its own rule for
    /// messages a phone sent.
    var hasReceipts: Bool { started && pause != .noKey }

    /// Whether a text for the app chat has a phone to go to, looked at
    /// now and without touching anything (routing asks this wherever a
    /// destination is chosen).
    var reach: Reach {
        guard started, pause != .noKey, pause != .stopped else { return .none }
        guard pause == nil, filesKnown, let link = machine else { return .notKnown }
        return deciding {
            if !link.devices.isEmpty { return .paired }
            return link.delegatedAssociations.isEmpty ? .none : .notKnown
        }
    }

    /// Whether carriers may leave the assistant's stores (plan §4.7 item
    /// 10). Asked by the manager at its removal sites, synchronously.
    func removalGate() -> RemovalGate {
        guard started else { return .unknown }
        guard usable(), let link = machine else { return .unknown }
        return link.removalGate()
    }

    // MARK: Small things the manager tells and asks

    /// The active-turn marker of a turn a phone message started could not
    /// be written (the carrier itself is saved). Counted for `doctor`.
    func noteMarkerFailure() {
        markerFailures += 1
    }

    func snapshot() -> Snapshot {
        let decision = authority
        decision?.begin()
        defer { decision?.end() }
        let devices = machine?.devices ?? []
        let visible = Set(devices.map { $0.key.hex })
        let recent = membership == nil ? heard : heard.filter { visible.contains($0.key) }
        return Snapshot(
            started: started, epoch: epoch, pause: pause, phase: machine?.currentPhase, devices: devices,
            wipeGeneration: machine?.wipeGeneration ?? 0, relaysUp: relaysUp, hasSet: set != nil, waiting: waiting.count,
            counted: counted, paired: paired, unpaired: unpaired, recoveries: recoveries, setsMade: setsMade, ticks: ticks,
            undetermined: undetermined != nil, heldSends: held.count, lostSends: lostSends, outdatedSends: outdatedSends,
            refusedSends: refusedSends,
            retiredDeliveries: retiredDeliveries, markerFailures: markerFailures,
            unknownWraps: intake.unknownWraps, mirrored: mirrored, resets: resets,
            erasuresOwed: machine?.erasuresOwed(now: clock.now()).count ?? 0,
            pairingOpen: machine?.pairingIsOpen(now: clock.now()) ?? false, offerSerial: openOfferSerial, idleUnplugs: idleUnplugs,
            heard: recent.mapValues { $0.seconds }, handing: handing, relayCount: relayCount, exitDrained: exitDrained,
            userDataWipes: userDataWipes)
    }

    func relayStatus() async -> RelaySet.Status? {
        await set?.status()
    }

    func currentSetForTesting() -> RelaySet? { set }

    /// Selftests only: an event as the pump of `source` hands it over.
    func deliverForTesting(_ event: RelaySetEvent, from source: RelaySet) { handle(event, from: source) }

    var diskForTesting: PhoneLinkDisk { disk }

    // MARK: From the relays, and the clock

    private func handle(_ event: RelaySetEvent, from source: RelaySet, route: PhoneRequestValidity? = nil) {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard started else { return }
        // What a set that is no longer this host's still delivers (it had
        // read it before it was ended) is dropped: it was read under a
        // link that is gone.
        guard let set, set === source else {
            retiredDeliveries += 1
            noteUnopened(event)
            return
        }
        guard usable(), var link = machine, let secret else { return noteUnopened(event) }
        switch event {
        case .connectivity(let up):
            relaysUp = up
            if up == 0 {
                for token in enrollmentConnections.values { token.revoke() }
                enrollmentConnections.removeAll()
            }
        case .wrap(let wrap, let relay, let live):
            let now = clock.now()
            let gate = link
            // (Stage S6.) While the assistant is not taking pairings (its
            // memory is being replaced, or an update has paused it), a
            // wrap from a key the link has nothing for is not opened: it
            // could only be a pairing request, and a pairing must not
            // complete in the middle of that. Looked at here, before the
            // wrap is opened: no try of the code is spent.
            let pairings = carriers?.phonePairingIsAdmitted ?? true
            switch intake.take(wrap, recipient: secret, now: now, admits: {
                gate.admitsSigner($0, now: now) && (pairings || gate.knows($0, now: now))
            }) {
            case .opened(let opened):
                let effects = link.receive(opened, now: now, live: live, entropy: &entropy)
                machine = link
                // (Stage S7.) A phone that is paired was heard just now.
                // (Stage S11.) Only from a live wrap: a backlog wrap (the
                // relays' stored events served again after a restart or a
                // reconnection) was sent whenever, and does not say the
                // phone is there now.
                if live, link.devices.contains(where: { LinkText.same($0.key.hex, opened.signer.hex) }) {
                    let hex = opened.signer.hex
                    // A first wrap after a quiet interval must not renew an
                    // inquiry that expired between two ticks.
                    if let last = heard[hex], last.adding(seconds: AssistantLink.presenceSeconds) < now {
                        for entry in liveRequests where entry.device == hex {
                            entry.inquiry?.lifetime.revoke()
                            entry.submission?.1.revoke()
                            entry.picker?.lifetime.revoke()
                        }
                    }
                    heard[hex] = now
                }
                // (0.2.80, C.0) The relay configuration a session's challenge
                // is issued under; a session newly completed through a saved
                // relay under that same configuration is evidence.
                if let device = link.devices.first(where: { LinkText.same($0.key.hex, opened.signer.hex) }) {
                    // The configuration of a challenge's first issuance; a
                    // repeated answer with the same challenge keeps it.
                    if let challenge = Self.challenge(effects, to: device.key), sessionConfig[device.key.hex]?.challenge != challenge {
                        enrollmentConnections.removeValue(forKey: device.key.hex)?.revoke()
                        sessionConfig[device.key.hex] = (challenge, relayConfiguration(assigning: true))
                    }
                    if Self.newlyCompletesSession(effects, with: device.key) {
                        enrollmentConnections.removeValue(forKey: device.key.hex)?.revoke()
                        if live { enrollmentConnections[device.key.hex] = PhoneRequestValidity() }
                        if throughSavedRelay(relay) { confirm(device) }
                    }
                }
                run(effects, liveInput: live ? opened : nil, route: route)
                // (When a save failed while the wrap was worked on, `run`
                // has ended the set, and this request goes with it.)
                if opened.stored { set.requestDeletion(of: [opened.wrapID]) }
            case .refused(.duplicate):
                if wrap.kind == GiftWrap.durableKind { set.requestDeletion(of: [wrap.id]) }
            case .refused:
                // From a stranger, or from a phone that can't be checked
                // yet. That one is told once it can be, and asks again.
                for device in phones(link).unchecked where isConnected(device.key) {
                    choiceWatch.missed(by: device.key.hex, tick: ticks)
                    noteMissing("answer", "it can't be checked now")
                }
            }
        }
    }

    private func refreshMembership(key: LinkPublicKey) { publisher?.refresh(key: key) }

    private func tick() {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        ticks += 1
        guard started else { return }
        for entry in liveRequests where entry.inquiry != nil || entry.submission != nil ||
            entry.picker != nil {
            if let picker = entry.picker {
                if !pickerAdmitted(picker, barrier: (carriers as? ConversationManager)?.browserSettingsMutation == true)
                    || !recentlyHeard(entry.device) {
                    picker.lifetime.revoke()
                }
                continue
            }
            if !inquiryAdmitted || !recentlyHeard(entry.device) {
                entry.inquiry?.lifetime.revoke()
                entry.submission?.1.revoke()
            }
        }
        // The files were not known, or something only they can account
        // for happened: the link is recovered from them. Or the first
        // assistant's phone link was reset.
        let reset = computerWasReset
        if pause != nil || recoverSoon || reset {
            if pause != .noKey || reset {
                revive()
                flush()
            }
            return
        }
        if let key = secret?.publicKey { refreshMembership(key: key) }
        guard usable(), retireRemoved(), var link = machine else { return }
        if !interrupted.isEmpty, link.devices.contains(where: { interrupted.contains($0.key.hex) }) {
            revive()
            return
        }
        let effects = link.tick(now: clock.now(), entropy: &entropy)
        machine = link
        run(effects)
        // (What a recovery inside `post`, `unpair` or `wipe` left kept.)
        flush()
        upkeepFiles()
        // (Stage S11)
        superviseDelivery()
        sayWork()
        watchList()
        giveChoiceHints()
        unplugIfIdle()
    }

    /// The relay connections end when nothing is left to hear (stage S6):
    /// the last phone left by itself, or the record of the last removed
    /// phone ended, and no pairing is open. Until then they stay: a
    /// removed phone is told so when it is heard. (`plug` makes a set
    /// again when a code is asked for.)
    private func unplugIfIdle() {
        guard set != nil, pause == nil, filesKnown, let link = machine,
              deciding({ !hasSomethingToHear(link) && phones(link).unchecked.isEmpty }) else { return }
        if openOffer != 0 { openOffer = 0 }
        idleUnplugs += 1
        retire()
    }

    /// A tick now (selftests move the clock and ask for one).
    func tickForTesting() { tick() }

    /// Selftests only: "a text is inside the assistant", set by hand (the
    /// manager's own callers are checked against it; the flag itself is
    /// checked with a text that really is inside: LO3).
    func setHandingForTesting(_ on: Bool) { handing = on }

    /// A phone that is no longer paired gets nothing more: what waited
    /// for it is withdrawn, before its farewell is handed over. The link's
    /// list of devices says it, with or without an `.unpaired` effect. One
    /// that cannot be checked now stays as it is.
    private func reconcile() {
        guard let link = machine, link.currentPhase == .ready else { return }
        let (allowed, unchecked) = phones(link)
        let now = allowed + unchecked
        for (hex, key) in known where !now.contains(where: { LinkText.same($0.key.hex, hex) }) {
            set?.cancel(recipient: key)
            known[hex] = nil
            heard[hex] = nil
            sessionConfig[hex] = nil
            enrollmentConnections.removeValue(forKey: hex)?.revoke()
            if waiting.contains(where: { $0.device.hex == hex }) { interrupted.insert(hex) }
            waiting.removeAll { LinkText.same($0.device.hex, hex) }
        }
        for device in now { known[device.key.hex] = device.key }
        var current: [String: Int64] = [:]
        for device in now { current[device.key.hex] = device.pairingGeneration }
        // A request admitted under a pairing that is no longer the one
        // there (removed, or paired again) has lost its authority.
        revokeRequests { device, pairing in current[device] != pairing }
        // (Stage S11) A phone that left takes its push registration along.
        delivery.dropUnpaired(now, preserving: Set(link.delegatedAssociations.map { $0.device.hex }))
        if audience != current {
            restartCandidates = restartIdentities(now, wipe: link.wipeGeneration) ?? []
            audience = current
            carriers?.phoneAudienceChanged()
        }
    }

    /// False when nothing was given to the relays. Otherwise `handed` says
    /// whether one of them took it.
    @discardableResult
    private func transmit(_ transmission: Transmission, picker: PhonePermission? = nil,
                          handed: RelaySet.Taken? = nil) -> Bool {
        guard let link = machine, let set else { return false }
        if membership == nil, link.delegatedAssociations.isEmpty {
            set.transmit(transmission, permission: picker, handed: handed)
            return true
        }
        let recipient = transmission.recipient
        if let device = link.devices.first(where: { $0.key == recipient }) {
            let permission = authority?.permission(device, wipe: link.wipeGeneration)
            guard device.association == nil || permission != nil else { return false }
            if let picker {
                guard membership != nil, configuration.production else { return false }
                set.transmit(transmission, permission: Self.pickerPermission(picker, association: device.association,
                                                                             delegated: permission), handed: handed)
            } else {
                set.transmit(transmission, permission: permission, handed: handed)
            }
            return true
        }
        guard picker == nil, Self.control(.transmit(transmission), to: recipient)?.type == .unpaired else { return false }
        set.transmit(transmission, handed: handed)
        return true
    }

    // The delegated permission must span publication. Its inner picker
    // veto never takes membership locks on a delegated link.
    nonisolated static func pickerPermission(_ picker: PhonePermission, association: LinkAssociation?,
                                             delegated: PhonePermission?) -> PhonePermission {
        guard (association == nil) == (delegated == nil) else { return PhonePermission(check: { false }) }
        guard let delegated else { return picker }
        return PhonePermission(handoff: { send in
            var sent = false
            return delegated.handoff { sent = picker.handoff(send) } && sent
        })
    }

    /// Carries out what the link said. The files are looked at before
    /// each effect: once they are not known, the rest is void.
    private func run(_ effects: [AssistantEffect], liveInput: LinkIntake.Opened? = nil, route: PhoneRequestValidity? = nil,
                     pickerReply: (LinkDevice, PhonePermission)? = nil) {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        suspendIfUnknown()
        guard pause == nil else { return }
        reconcile()
        var queue = effects
        while !queue.isEmpty {
            suspendIfUnknown()
            guard pause == nil else { return }
            switch queue.removeFirst() {
            case .transmit(let transmission):
                if let (original, permission) = pickerReply, transmission.recipient == original.key {
                    guard let link = machine, link.wipeGeneration == original.wipeAcknowledged,
                          link.devices.contains(where: {
                              $0.key == original.key && $0.pairingGeneration == original.pairingGeneration &&
                              $0.association == original.association && $0.pairedAt == original.pairedAt &&
                              $0.wipeAcknowledged == original.wipeAcknowledged
                          }) else { continue }
                    transmit(transmission, picker: permission)
                } else { transmit(transmission) }
            case .process(let item):
                guard machine?.devices.contains(where: { $0.key == item.device }) == true else { continue }
                queue += process(item, liveInput: liveInput, route: route)
            case .lookup(let lookup):
                guard var link = machine else { return }
                guard link.devices.contains(where: { $0.key.hex == lookup.receipt.device }) else { continue }
                let result = carriers?.lookupPhoneCarrier(id: lookup.carrierID) ?? .unreadable
                let more = link.lookupResult(lookup.receipt, result, now: clock.now())
                machine = link
                queue += more
            case .notice(let device, let message):
                // (Stage S11) Whether the app is in front: what the ping
                // rule reads. Nothing else of a notice is used.
                if message.type == .presence, let state = message.text("state") { delivery.notePresence(device, state: state) }
            case .paired(let device):
                guard machine?.isAuthorized(device.key, pairing: device.pairingGeneration) == true else { continue }
                paired += 1
                carriers?.phoneWasPaired(device)
            case .unpaired:
                unpaired += 1
            case .counted(let counter):
                counted[counter.rawValue, default: 0] += 1
            }
        }
        suspendIfUnknown()
        guard pause == nil else { return }
        reconcile()
        plug()
        if !waiting.isEmpty { startDrain() }
    }

    /// An input the link handed on. A text waits for the inbound core
    /// (which suspends); what this stage does not do is settled at once.
    private func process(_ item: LinkInboundItem, liveInput: LinkIntake.Opened?,
                         route: PhoneRequestValidity?) -> [AssistantEffect] {
        guard var link = machine else { return [] }
        defer { machine = link }
        switch item.kind {
        case .chat:
            waiting.append(item)
            return []
        case .file, .inlineFile:
            // Stage S10: in order with the texts (a text's files come
            // before it).
            waiting.append(item)
            return []
        case .request(let message):
            let accepted = Self.directRequest(item, message, liveInput)
            if let taken = takeRequest(item, message, link: &link, route: accepted ? route : nil) { return taken }
            switch item.requestClass {
            case .inquiry?, .secretInquiry?, nil:
                // Stage S9: no answer; the phone's own rule covers an
                // unanswered inquiry.
                counted["inquiry", default: 0] += 1
                noteMissing("answer", "a question that isn't answered here")
                return []
            case .mutation?, .secretMutation?:
                // Nothing runs: the request is settled as refused.
                let outcome = ItemOutcome.refused(code: Self.unsupportedCode)
                if item.receipts.isEmpty {
                    return link.finishRequest(item, outcome: outcome, now: clock.now(), entropy: &entropy)
                }
                return link.finishEffect(item, outcome: outcome, now: clock.now(), entropy: &entropy)
            }
        }
    }

    // MARK: Typed requests (stage S8, plan §3.8)

    // Closing a gap may emit several process effects. Only the exact
    // numbered operation in this live wrap can inherit the accepting route.
    private static func directRequest(_ item: LinkInboundItem, _ message: ControlMessage,
                                      _ input: LinkIntake.Opened?) -> Bool {
        guard let receipt = item.receipts.first else { return directDiscovery(item, input) }
        guard let input, input.signer == item.device, input.envelope.messageID == item.itemID,
              input.envelope.number == receipt.number else { return false }
        guard message.type == .command, let action = message.value("operation")?.member("action")?.stringValue,
              ["pick", "create", "edit", "delete", "enroll"].contains(action) else { return true }
        guard input.stored, input.envelope.sentAt == item.sentAt, input.envelope.generation == receipt.generation,
              case .control(let original) = input.envelope.body else { return false }
        return original == message
    }

    // An unnumbered inquiry has no envelope id. Only the exact control
    // from this live, authenticated wrap may inherit its relay line.
    private static func directDiscovery(_ item: LinkInboundItem, _ input: LinkIntake.Opened?) -> Bool {
        guard item.requestClass == .inquiry, item.receipts.isEmpty,
              case .request(let message) = item.kind, message.type == .stateGet, !message.carriesSecret,
              AssistantDiscovery.wantsDirectory(message) || AssistantDiscovery.wantsPicker(message) ||
                  PhonePickerHosts.exact(message) != nil,
              let input, input.signer == item.device, input.stored, input.envelope.sentAt == item.sentAt,
              input.envelope.messageID == nil, input.envelope.number == nil, input.envelope.generation == nil,
              case .control(let original) = input.envelope.body, let id = original.requestID,
              LinkText.same(id, item.itemID) else { return false }
        return original == message // ControlMessage compares the full encoding byte for byte.
    }

    /// The requests this stage answers; nil for any other (refused or left
    /// unanswered as before). Each runs in a task of its own: the link has
    /// admitted the numbered ones in order, and a later `stop` is not
    /// queued behind an earlier request that is still running (plan §3.8,
    /// "Order and waiting").
    private func takeRequest(_ item: LinkInboundItem, _ message: ControlMessage, link: inout AssistantLink,
                             route: PhoneRequestValidity?) -> [AssistantEffect]? {
        // This form never reaches the line handler, even on rejection or
        // when there is no carrier. Link already saved its started receipt.
        if message.type == .command, message.has("operation") {
            return takeOperation(item, message, link: &link, route: route)
        }
        guard let carriers else { return nil }
        // (Codex round 2, a note: a request's validity is registered only
        // for a type this stage handles, once its shape is checked; nothing
        // is left registered for one settled as before.)
        switch message.type {
        case .stateGet:
            // An inquiry: no number, no record; asking twice is harmless.
            guard item.receipts.isEmpty,
                  let context = requestContext(of: item, in: link, route: route, discovery: message) else { return nil }
            let mine = epoch
            requestsInFlight += 1
            let lifetime = context.inquiry?.lifetime
            let association = link.devices.first { $0.key == context.device }?.association
            Task { @MainActor [weak self, weak carriers] in
                var state: ControlMessage?
                if let self, self.configuration.production, let manager = carriers as? ConversationManager {
                    if self.membership == nil, (try? AssistantDiscovery.directoryRequest(id: context.requestID)) == message {
                        return await self.answerDirectory(message, context, epoch: mine, manager: manager)
                    }
                    if (try? AssistantDiscovery.pickerRequest(id: context.requestID)) == message {
                        return await self.answerChoices(message, context, of: association, epoch: mine, manager: manager)
                    }
                }
                if let self, self.configuration.production, let lifetime,
                   message.has("host_query"), let manager = carriers as? ConversationManager {
                    // Finish on this same callback. The ordinary state path
                    // closes discovery before it takes its transport decision.
                    defer {
                        lifetime.revoke()
                        self.requestsInFlight -= 1
                        self.liveRequests.removeAll { $0.validity === context.validity }
                    }
                    await withTaskCancellationHandler {
                        guard context.validity.isValid else { return }
                        await manager.phoneHostState(message, context: context) { original, result, read in
                            guard let read, result != original,
                                  self.currentPickerReply(context, epoch: mine),
                                  let permission = try? read.hostDelivery(),
                                  lifetime.isValid, !Task.isCancelled else {
                                self.answer(original, context: context, epoch: mine)
                                return
                            }
                            self.answer(result, context: context, epoch: mine, hosts: permission)
                        }
                    } onCancel: { lifetime.revoke() }
                    return
                }
                if let lifetime {
                    state = await withTaskCancellationHandler(operation: {
                        defer { lifetime.revoke() }
                        return await context.validity.settled() ? await carriers?.phoneState(message, context: context) : nil
                    }, onCancel: { lifetime.revoke() })
                } else if await context.validity.settled() {
                    state = await carriers?.phoneState(message, context: context)
                    _ = await context.validity.settled()
                } else {
                    state = nil
                }
                guard let self else { return }
                self.requestsInFlight -= 1
                defer { self.liveRequests.removeAll { $0.validity === context.validity } }
                // This host handles push on each link, independently of any
                // directory privileges. Give all original sections priority.
                if let original = state, self.configuration.pushEndpoint != nil, self.delivery.push != nil,
                   AssistantDiscovery.wantsPushRoute(message),
                   let decorated = try? AssistantDiscovery.addingPushRoute(to: original, for: message) {
                    state = decorated
                }
                self.answer(state, context: context, epoch: mine)
            }
            return []
        case .command, .routeSet, .stop:
            // A numbered mutation: the link recorded its receipt as begun,
            // durably, when it admitted it (an effect has no carrier: S3,
            // plan §4.7 item 11), so a crash from here on settles it
            // `uncertain` at the next start and it is never run twice.
            guard !item.receipts.isEmpty, let context = requestContext(of: item, in: link) else { return nil }
            let mine = epoch
            let once = RequestOnce()
            requestsInFlight += 1
            let work = message.type != .command || !ConversationManager.upgradeExempt(message.text("line") ?? "")
            if work { requestWork += 1 }
            Task { @MainActor [weak self, weak carriers] in
                defer { if work { self?.requestWork -= 1 } }
                let early: @MainActor (PhoneRequestResult) -> Void = { [weak self] result in
                    let allowed = context.validity.isValid
                    // Busy at this instant: the same result is given again
                    // at the return, after a wait.
                    guard allowed || context.validity.isRevoked else { return }
                    self?.finishRequest(item, result, epoch: mine, once: once, validity: context.validity, allowed: allowed)
                }
                let (result, allowed) = await Self.handled(context.validity, code: \.code,
                    busy: PhoneRequestResult(ok: false, code: "busy", lines: [])) {
                    await carriers?.runPhoneRequest(message, context: context, deliver: early)
                        ?? PhoneRequestResult(ok: false, code: Self.unsupportedCode, lines: [])
                }
                self?.finishRequest(item, result, epoch: mine, once: once, validity: context.validity, allowed: allowed)
            }
            return []
        case .keyAdd, .keyReplace, .serverSave:
            // Stage S9a (plan §3.9). With a key: outside the numbered
            // stream, recorded by the link as begun before it was handed on
            // (a resend while this runs is "in progress"; one that finds
            // only "begun" after a restart is `uncertain`, never run
            // again). `server_save` without a key: numbered, its receipt
            // begun when the link admitted it, as a `route_set`.
            let numbered = !item.receipts.isEmpty
            guard numbered == (message.type == .serverSave && !message.has("key")),
                  let context = requestContext(of: item, in: link) else { return nil }
            let mine = epoch
            let once = RequestOnce()
            requestsInFlight += 1
            requestWork += 1
            Task { @MainActor [weak self, weak carriers] in
                defer { self?.requestWork -= 1 }
                let (result, allowed) = await Self.provider(message, context: context, carriers: carriers)
                self?.finishProviderRequest(item, result, epoch: mine, once: once, validity: context.validity, allowed: allowed)
            }
            return []
        case .serverCheck:
            // An inquiry (no number, no record: asking twice is harmless),
            // answered to the asking phone alone, under the link and the
            // pairing it was asked under.
            guard item.receipts.isEmpty, let context = requestContext(of: item, in: link) else { return nil }
            let mine = epoch
            requestsInFlight += 1
            Task { @MainActor [weak self, weak carriers] in
                let (result, _) = await Self.provider(message, context: context, carriers: carriers)
                guard let self else { return }
                self.requestsInFlight -= 1
                self.liveRequests.removeAll { $0.validity === context.validity }
                self.answerCheck(item, result, context: context, epoch: mine)
            }
            return []
        case .pushRegister:
            // (Stage S11, plan §7.1) Numbered, its receipt begun when the
            // link admitted it: saved for the phone's current pairing, then
            // settled with its `result`, in this step. Nothing suspends, so
            // no authority is registered for it.
            guard !item.receipts.isEmpty, let device = link.devices.first(where: { LinkText.same($0.key.hex, item.device.hex) }),
                  let token = message.text("token"), let capability = message.text("capability"),
                  let environment = message.text("environment") else { return nil }
            func finishRegistration(_ ok: Bool) -> [AssistantEffect] {
                let code = ok ? "ok" : "storage"
                let reply = try? ControlMessage(.result, [
                    .init("id", .string(item.itemID)), .init("ok", .bool(ok)), .init("code", .string(code)), .init("lines", .array([])),
                ])
                return link.finishEffect(item, outcome: .result(ok: ok, code: code), reply: reply, now: clock.now(), entropy: &entropy)
            }
            if let hint = message.text("notification_route") {
                return finishRegistration(delivery.register(device: device, token: token, capability: capability,
                                                            environment: environment, notificationRoute: hint, now: clock.now()))
            }
            let ok = delivery.register(device: device, token: token, capability: capability, environment: environment, now: clock.now())
            return finishRegistration(ok)
        case .signIn, .computerLogin, .removal:
            // Stage S9b (plan §3.9). `siwc status` asks (no number, no
            // record: answered as a `server_check`); `siwc finish` carries
            // the sign-in address (outside the numbered stream, recorded by
            // the link as begun before it was handed on); every other
            // action, `chatgpt_computer_login` and `remove` are numbered,
            // their receipts begun when the link admitted them.
            let inquiry = message.requestClass == .inquiry
            let numbered = !item.receipts.isEmpty
            guard numbered == (message.requestClass == .mutation), let context = requestContext(of: item, in: link) else { return nil }
            let mine = epoch
            requestsInFlight += 1
            if inquiry {
                Task { @MainActor [weak self, weak carriers] in
                    let (result, _) = await Self.provider(message, context: context, carriers: carriers)
                    guard let self else { return }
                    self.requestsInFlight -= 1
                    self.liveRequests.removeAll { $0.validity === context.validity }
                    self.answerCheck(item, result, context: context, epoch: mine)
                }
                return []
            }
            let once = RequestOnce()
            requestWork += 1
            Task { @MainActor [weak self, weak carriers] in
                defer { self?.requestWork -= 1 }
                let (result, allowed) = await Self.provider(message, context: context, carriers: carriers)
                self?.finishProviderRequest(item, result, epoch: mine, once: once, validity: context.validity, allowed: allowed)
            }
            return []
        default:
            return nil
        }
    }

    // MARK: The app chat as a destination of Sign in with ChatGPT notices (stage S9b)

    /// The app chat's identity as the destination of a notice that must
    /// never reach another audience (plan §3.4, the Sign in with ChatGPT
    /// exception): this assistant's key, its wipe generation, and every
    /// paired phone with its pairing generation. Any of them changing (a
    /// wipe, a reset with a new key, a phone paired, removed or paired
    /// again) makes it another destination. Nil when no phone is paired.
    /// A digest of public values only; never a key.
    var noticeIdentity: String? {
        guard started, pause == nil, filesKnown, let link = machine, let key = secret?.publicKey else { return nil }
        // (With the phones that cannot be checked now: the audience is the
        // same one until the list says otherwise.)
        let now = self.phones(link)
        let everyone = now.allowed + now.unchecked
        guard !everyone.isEmpty else { return nil }
        let phones = everyone.map { $0.key.hex.lowercased() + ":" + String($0.pairingGeneration) }.sorted().joined(separator: ",")
        return Self.noticeIdentity(assistant: key.hex.lowercased(), wipe: link.wipeGeneration, phones: phones)
    }

    static func noticeIdentity(assistant: String, wipe: Int64, phones: String) -> String {
        "phone:" + SettingsDigest.of("briglia-siwc-phone-assistant:" + assistant) + ":w" + String(wipe) + ":"
            + SettingsDigest.of("briglia-siwc-phone-audience:" + phones)
    }

    /// What became of a notice for the app chat.
    enum BoundNoticeOutcome: Equatable {
        /// In the outgoing log's file (the link's commit).
        case written
        /// Not in the log as far as this host knows, and not kept by it:
        /// the caller keeps owning the notice and may try it again later.
        /// (After a save whose outcome could not be read back the entry may
        /// in fact be in the file: a later try can then send it twice; it
        /// is never lost.)
        case notWritten
        /// Not for this app chat any more, or refused for good.
        case refused
    }

    /// A notice for the app chat, written only while the app chat is still
    /// `identity`: the identity is read and the text handed to the outgoing
    /// log in one step of this actor, as Telegram's transport rechecks its
    /// generation at the send.
    ///
    /// `durable` (the plan notices, the invitation: the caller marks them
    /// delivered on `.written`): `.written` only when the entry is in the
    /// log's file. Nothing is kept by this host for them: a text this host
    /// holds in memory, or one whose save failed, is `.notWritten`, and the
    /// caller's own retry is the only one, so the notice is never sent by
    /// both, and never lost to a crash between a mark and a flush (Codex S9b
    /// round 1, C3). A notice never overtakes a text this host keeps: while
    /// one stays kept after a flush, the notice waits (`.notWritten`).
    /// Not `durable` (a sign-in's end, with no mark): as the chat's own
    /// texts, kept in memory when its save fails (`deliver`).
    func sendBoundNotice(_ text: String, identity: String, durable: Bool = true) -> BoundNoticeOutcome {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard noticeIdentity == identity else {
            boundNoticesRefused += 1
            return .refused
        }
        guard durable else {
            do {
                try deliver(text, role: .assistant, only: nil)
                boundNoticesSent += 1
                return .written
            } catch {
                refusedSends += 1
                return .refused
            }
        }
        if hasKept { flush() }
        if hasKept {
            boundNoticesDeferred += 1
            return .notWritten
        }
        switch post(text, role: .assistant, only: nil, keepUndetermined: false) {
        case .taken:
            boundNoticesSent += 1
            return .written
        case .unknown, .refused(.filesNotKnown), .refused(.storage):
            boundNoticesDeferred += 1
            return .notWritten
        case .refused:
            refusedSends += 1
            return .refused
        }
    }

    // MARK: Numbered assistant operations

    private func registerPicker(_ operation: AssistantOperation, context: PhoneRequestContext, receipt: ReceiptKey,
                                device: LinkDevice, assistant: LinkPublicKey, save: Int) -> PhonePickerRegistration? {
        guard case .pick = operation.action, save != 0, inquiryAdmitted, let carriers,
              !HostExitPlan.closing, !HostQuit.shared.accepted, !HostQuit.shared.sealed,
              !Task.isCancelled, SettingsCapture.current == nil, !SettingsSupersede.maintenanceWrite,
              device.pairingGeneration > 0, device.wipeAcknowledged == context.wipeGeneration,
              recentlyHeard(device.key.hex),
              let index = liveRequests.lastIndex(where: { $0.validity === context.validity }),
              let connection = liveRequests[index].connection, !connection.isRevoked,
              let route = liveRequests[index].route, !route.isRevoked else { return nil }
        if operation.target.isMain {
            guard publisher != nil, membership == nil, assistant == operation.computer,
                  device.association == nil else { return nil }
        } else {
            guard publisher == nil, let membership, membership.profile == operation.target.id,
                  assistant != operation.computer else { return nil }
        }
        let writer: SettingsWriter?
        if let manager = carriers as? ConversationManager {
            guard configuration.production || pickerLabOwner(manager),
                  manager.pickerAdmissionOpen,
                  let current = manager.settingsWriterStorage, current.host === manager,
                  SettingsClient.inProcessWriter === current, !current.gate.isHeld, current.gate.queued == 0,
                  current.gate.admissionClosedReason == nil,
                  AssistantProfile.isDefault == operation.target.isMain,
                  AssistantProfile.selectedName == operation.target.id,
                  operation.target.isMain || MemberEntry.generation == operation.target.generation
            else { return nil }
            writer = current
        } else {
            guard !configuration.production else { return nil }
            writer = nil
        }
        let extra: PhoneExtraPicker.Pin?
        if configuration.production, !operation.target.isMain {
            guard let manager = carriers as? ConversationManager, let writer, manager.canBeginPhonePicker,
                  let pin = PhoneExtraPicker.Pin(manager, writer: writer, assistant: assistant),
                  operation.computer == pin.computer, operation.target.key == assistant,
                  operation.target.generation == pin.generation else { return nil }
            extra = pin
        } else { extra = nil }
        let picker = PhonePickerRegistration(carrier: carriers, writer: writer, epoch: epoch,
            assistant: assistant, device: device, receipt: receipt, operation: operation,
            transport: context.validity, connection: connection, route: route,
            pickerLaunch: .picker(production: configuration.production, main: operation.target.isMain), extra: extra)
        liveRequests[index].picker = picker
        return picker
    }

    private func pickerAdmitted(_ picker: PhonePickerRegistration, barrier: Bool) -> Bool {
        guard started, picker.epoch == epoch, !recoverSoon, grantTransition == nil, pause == nil,
              filesKnown, set != nil, relaysUp > 0, let carriers, carriers === picker.carrier,
              carriers.phoneIntakeIsOpen, !HostQuit.shared.accepted, !HostQuit.shared.sealed,
              picker.lifetime.isValid else { return false }
        if let manager = carriers as? ConversationManager {
            return (configuration.production || pickerLabOwner(manager))
                && manager.phoneLink === self && (manager.channels[.phone] as? PhoneLinkService) === self
                && picker.admits(manager, underBarrier: barrier)
        }
        return !configuration.production && carriers.phonePairingIsAdmitted
    }

    /// Also used under publication, settings and membership readers.
    /// Never ask Link for devices or call the retained permission here.
    func pickerIdentity(_ request: PhoneOperationRequest, barrier: Bool = false) -> PhonePickerRegistration? {
        let context = request.context
        guard request.service === self, let picker = context.picker, picker.running,
              picker.validity === context.validity, picker.assistant == request.assistant,
              picker.receipt == request.item, picker.device.key == context.device,
              picker.device.association == request.association,
              picker.device.pairingGeneration == context.pairingGeneration,
              picker.receipt.generation == context.wipeGeneration,
              picker.body.elementsEqual(request.operation.json.encoded().utf8),
              let entry = liveRequests.first(where: { $0.picker === picker }),
              entry.validity === picker.transport, entry.connection === picker.connection, entry.route === picker.route,
              entry.device == context.device.hex, entry.pairing == context.pairingGeneration,
              LinkText.same(entry.id, context.requestID) else { return nil }
        guard !Task.isCancelled, !context.validity.isRevoked, pickerAdmitted(picker, barrier: barrier),
              requestWork > 0, requestsInFlight > 0, recentlyHeard(entry.device),
              let connection = entry.connection, enrollmentConnections[entry.device] === connection,
              entry.route?.isRevoked == false, machine?.assistant == picker.assistant,
              secret?.publicKey == picker.assistant, machine?.wipeGeneration == context.wipeGeneration else {
            picker.lifetime.revoke()
            return nil
        }
        return picker
    }

    /// Call outside the writer's locks. An unrelated candidate must never
    /// revoke the authentic registration.
    func registeredPicker(_ request: PhoneOperationRequest, carriers owner: PhoneLinkCarriers) -> PhonePickerRegistration? {
        let managerCallback = configuration.production || owner is ConversationManager
        guard carriers === owner, let picker = pickerIdentity(request),
              !managerCallback || PhonePickerRegistration.callback === picker else { return nil }
        let device = picker.device
        guard !managerCallback || PhoneExperiment.isEnabled(),
              request.context.validity.isValid, let link = machine,
              deciding({
                  link.isAuthorized(device.key, pairing: device.pairingGeneration) && link.devices.contains {
                      $0.key == device.key && $0.pairingGeneration == device.pairingGeneration &&
                      $0.pairedAt == device.pairedAt && $0.association == device.association &&
                      $0.wipeAcknowledged == picker.receipt.generation
                  }
              }), picker.lifetime.isValid else {
            picker.lifetime.revoke()
            return nil
        }
        return picker
    }

    private func takeOperation(_ item: LinkInboundItem, _ message: ControlMessage, link: inout AssistantLink,
                               route: PhoneRequestValidity?) -> [AssistantEffect] {
        guard item.requestClass == .mutation, item.receipts.count == 1, let receipt = item.receipts.first,
              receipt.device == item.device.hex, receipt.generation == link.wipeGeneration, receipt.number > 0,
              let id = message.requestID, LinkText.same(id, item.itemID), !message.has("line"),
              secret?.publicKey == link.assistant,
              let device = link.devices.first(where: { $0.key == item.device }),
              link.isAuthorized(item.device, pairing: device.pairingGeneration),
              let operation = try? AssistantOperation(request: message, assistant: link.assistant,
                                                       pairing: device.pairingGeneration),
              acceptsRoute(operation, from: device),
              let context = requestContext(of: item, in: link, operation: operation, route: route) else {
            // There is no verified request to which a public result could
            // be bound. Refuse the numbered item without echoing any field.
            return link.finishEffect(item, outcome: .refused(code: "invalid"), now: clock.now(), entropy: &entropy)
        }
        let mine = epoch
        let owed = HostQuit.shared.beginSave()
        let transport = PhoneOperationRequest(service: self, assistant: link.assistant, context: context,
                                              item: receipt, association: device.association, operation: operation)
        let first = registered(transport, device: device, save: owed)
        requestsInFlight += 1
        requestWork += 1
        Task { @MainActor [self] in
            var attempt = first
            defer {
                attempt.picker?.lifetime.revoke()
                context.validity.revoke()
                liveRequests.removeAll { $0.validity === context.validity }
                requestsInFlight -= 1
                requestWork -= 1
                HostQuit.shared.endSave(owed)
                if [.create, .edit, .delete].contains(operation.action.kind) { assistantsChanged() }
            }
            // The phone, as the look that lets the request go on found it.
            // Nobody looks at the list again for that: right after a look
            // that found it free the next one may be writing.
            @MainActor func present() async -> LinkDevice? {
                let found = await judged(transport, epoch: mine) { there, _ -> [LinkDevice]? in
                    guard there, let link = machine else { return [] }
                    return link.devices.filter { $0.key == context.device && $0.pairingGeneration == context.pairingGeneration }
                }
                return found?.first
            }
            guard await present() != nil else { return }
            let deadline = DispatchTime.now() + Self.trySeconds
            var result = await perform(attempt, save: owed)
            while canWait(attempt, result), DispatchTime.now() < deadline {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard let there = await present(), let next = registeredAgain(transport, device: there, save: owed) else { return }
                attempt = next
                result = await perform(attempt, save: owed)
            }
            if canWait(attempt, result) {
                result = refusal(transport, device: device)
                attempt = OperationAttempt(request: transport, picker: nil, enrollment: nil)
            }
            // It is over, and only a phone that is gone is not told how it
            // ended. That its callback ended says nothing about the phone.
            await judged(transport, epoch: mine) { there, late -> Void? in
                guard there, var after = machine else { return () }
                let deliver = attempt.enrollment.map { currentEnrollmentReply(context, $0, assistant: attempt.request.assistant) } ?? true
                if !deliver, !late, result != nil, configuration.production { return nil }
                let verified = deliver ? result?.verified(for: attempt.request, message: message) : nil
                let effects = after.finishEffect(item, outcome: verified?.outcome ?? .uncertain, reply: verified?.reply,
                                                 now: clock.now(), entropy: &entropy)
                machine = after
                let permission = verified == nil ? nil : attempt.enrollment?.delivery
                run(effects, pickerReply: permission.map { (device, $0) })
                return ()
            }
        }
        return []
    }

    /// One try of a numbered request, and what it is registered as.
    private struct OperationAttempt {
        let request: PhoneOperationRequest
        let picker: PhonePickerRegistration?
        let enrollment: MainEnrollment?
    }

    private func registered(_ request: PhoneOperationRequest, device: LinkDevice, save: Int) -> OperationAttempt {
        let context = request.context
        guard let picker = registerPicker(request.operation, context: context, receipt: request.item, device: device,
                                          assistant: request.assistant, save: save) else {
            let enrollment = liveRequests.last(where: { $0.validity === context.validity })?.mainEnrollment
            return OperationAttempt(request: request, picker: nil, enrollment: enrollment)
        }
        var caller = PhoneRequestContext(device: context.device, requestID: context.requestID,
            pairingGeneration: context.pairingGeneration, wipeGeneration: context.wipeGeneration,
            validity: picker.validity)
        caller.picker = picker
        return OperationAttempt(request: again(request, context: caller), picker: picker, enrollment: nil)
    }

    /// The same request for another try, which has begun nothing yet.
    private func again(_ request: PhoneOperationRequest, context: PhoneRequestContext) -> PhoneOperationRequest {
        PhoneOperationRequest(service: self, assistant: request.assistant, context: context, item: request.item,
                              association: request.association, operation: request.operation)
    }

    /// A fresh registration for the phone that was just found. The one
    /// before ended with its try. Nil when the request is over.
    private func registeredAgain(_ transport: PhoneOperationRequest, device: LinkDevice, save: Int) -> OperationAttempt? {
        var context = transport.context
        guard let link = machine, let index = liveRequests.firstIndex(where: { $0.validity === context.validity })
        else { return nil }
        liveRequests[index].picker?.lifetime.revoke()
        liveRequests[index].picker = nil
        if let operation = liveRequests[index].enrollment {
            var admitted: AdmittedEnrollment?
            if let connection = liveRequests[index].connection, let route = liveRequests[index].route {
                admitted = admitEnrollment(operation, &context, receipt: transport.item, device: device, link: link,
                                           connection: connection, route: route)
            }
            liveRequests[index].submission = admitted?.submission
            liveRequests[index].mainEnrollment = admitted?.main
        }
        return registered(again(transport, context: context), device: device, save: save)
    }

    /// Nil: nobody knows whether it was done.
    private func perform(_ attempt: OperationAttempt, save: Int) async -> PhoneOperationReceipt? {
        let request = attempt.request
        do {
            try Task.checkCancellation()
            guard let carriers else { return try request.unavailable() }
            guard save != 0, carriers.phoneIntakeIsOpen, carriers.phonePairingIsAdmitted else { return try request.refusal(.busy) }
            defer {
                attempt.enrollment?.task = nil
                request.context.enrollment?.revoke()
            }
            if let picker = attempt.picker {
                return try await PhonePickerRegistration.$callback.withValue(picker) {
                    try await withTaskCancellationHandler {
                        picker.running = true
                        defer {
                            picker.running = false
                            picker.lifetime.revoke()
                        }
                        try Task.checkCancellation()
                        return try await carriers.runPhoneOperation(request)
                    } onCancel: { picker.lifetime.revoke() }
                }
            }
            guard let enrollment = attempt.enrollment else { return try await carriers.runPhoneOperation(request) }
            enrollment.task = SettingsCommitGate.currentTaskKey()
            let receipt = try await carriers.runPhoneOperation(request)
            guard let manager = carriers as? ConversationManager, registeredEnrollment(request, carriers: manager) != nil
            else { throw PhoneRequestValidity.Revoked() }
            return receipt
        } catch {
            // This includes cancellation and ambiguous writes. The
            // transport has no evidence that the effect did not run.
            return nil
        }
    }

    /// An AI choice or an enrollment that has begun nothing can wait for
    /// what is in its way: a settings save, a question, a file in use.
    private func canWait(_ attempt: OperationAttempt, _ result: PhoneOperationReceipt?) -> Bool {
        guard configuration.production, let manager = carriers as? ConversationManager,
              [.pick, .enroll].contains(attempt.request.operation.action.kind), !attempt.request.start.begun,
              !Task.isCancelled, !manager.upgradeShutdown.exiting, !shuttingDown else { return false }
        return result.map { [.unavailable, .busy].contains($0.code) } ?? true
    }

    private var shuttingDown: Bool { HostQuit.shared.accepted || HostQuit.shared.sealed || HostExitPlan.closing }

    /// After the wait: nothing was changed, and it can be asked again. When
    /// an earlier delivery of the same choice was let in, the phone hears
    /// what became of that one; nil while nothing says so. `device`: the
    /// phone as it was when it asked. The list of phones is not needed for
    /// this, and it may be in use.
    private func refusal(_ transport: PhoneOperationRequest, device: LinkDevice) -> PhoneOperationReceipt? {
        guard let manager = carriers as? ConversationManager else { return nil }
        let pick = transport.operation.action.kind == .pick
        var code = AssistantOperationResult.Code.busy
        do {
            if pick {
                let authority = try UpgradeAuthority.phone(device, link: transport.assistant.hex,
                    epoch: PhonePrivateFile.epoch(dataDirectory), wipe: transport.context.wipeGeneration)
                let intent = PickerIntent(transport.operation, authority: authority)
                guard let id = intent.receiptID(for: transport.operation) else { return nil }
                let before = try SettingsPendingStore.update { SettingsCallerRequests.lookup(id, in: $0) }
                if before.state != "unknown" {
                    let noted = before.state == "pending" ? "pending" : before.code ?? ""
                    guard before.digest == intent.digest, let known = AssistantOperationResult.Code(rawValue: noted) else { return nil }
                    code = known
                }
            }
            if code == .busy {
                let obstacle = (pick ? manager.phonePickerObstacle : manager.phoneDiscoveryObstacle) ?? manager.mainWorkObstacle
                noteMissing(pick ? "change of its AI" : "connection to an assistant", obstacle ?? "a file in use")
            }
            return try transport.receipt(AssistantOperationResult(for: transport.operation, code: code))
        } catch { return nil }
    }

    private func currentEnrollmentReply(_ context: PhoneRequestContext, _ registration: MainEnrollment,
                                        assistant: LinkPublicKey) -> Bool {
        guard !Task.isCancelled, inquiryAdmitted, recentlyHeard(context.device.hex),
              let manager = carriers as? ConversationManager, manager.mainEnrollmentReady,
              (try? mainPickerIdentity(for: manager)) == assistant,
              (try? PhoneOperationActivation.pickerSeal()) == registration.pin.seal,
              (try? PhoneDiscovery.Admission.grant(self, context, assistant)) == registration.pin.grant,
              let entry = liveRequests.first(where: { $0.validity === context.validity }),
              entry.mainEnrollment === registration, entry.connection === enrollmentConnections[entry.device],
              let link = machine, link.wipeGeneration == context.wipeGeneration else { return false }
        return link.devices.contains {
            registration.session.matches($0, context: context, epoch: epoch, connection: entry.connection, route: entry.route)
        } && registration.delivery.allows()
    }

    // Only a veto. Neither the inquiry window nor the numbered writer
    // registration may be reopened to deliver a result.
    static func pickerRouteCurrent(connection: PhoneRequestValidity?, current: PhoneRequestValidity?,
                                   route: PhoneRequestValidity?) -> Bool {
        guard let connection, let route else { return false }
        return connection === current && connection.isValid && route.isValid
    }

    private func currentPickerReply(_ transport: PhoneRequestContext, epoch mine: Int, list: Bool = false) -> Bool {
        let device = transport.device
        guard !Task.isCancelled, epoch == mine, inquiryAdmitted, recentlyHeard(device.hex), transport.validity.isValid,
              let manager = carriers as? ConversationManager, list || manager.phonePickerRuntimeReady,
              let link = machine, link.assistant == secret?.publicKey,
              link.wipeGeneration == transport.wipeGeneration, PhoneExperiment.isEnabled(),
              let entry = liveRequests.first(where: { $0.validity === transport.validity }),
              entry.device == device.hex, entry.pairing == transport.pairingGeneration,
              LinkText.same(entry.id, transport.requestID), entry.picker == nil,
              Self.pickerRouteCurrent(connection: entry.connection, current: enrollmentConnections[entry.device],
                                      route: entry.route),
              let inquiry = transport.inquiry, entry.inquiry === inquiry, inquiry.assistant == link.assistant,
              inquiry.epoch == mine, inquiry.wipe == transport.wipeGeneration, inquiry.pickerLaunch.current,
              inquiry.transport.allows() else { return false }
        let original = inquiry.device
        if let extra = inquiry.extra {
            guard extra.assistant == link.assistant, let writer = manager.settingsWriterStorage,
                  extra.attached(manager, writer: writer) else { return false }
        } else {
            guard original.association == nil, (try? mainPickerIdentity(for: manager)) == link.assistant else { return false }
        }
        guard original.key == device, original.pairingGeneration == transport.pairingGeneration,
              original.wipeAcknowledged == transport.wipeGeneration else { return false }
        return deciding {
            link.isAuthorized(device, pairing: entry.pairing) && link.devices.contains {
                $0.key == device && $0.pairingGeneration == entry.pairing && $0.association == original.association &&
                    $0.wipeAcknowledged == transport.wipeGeneration && $0.pairedAt == original.pairedAt
            }
        }
    }

    /// The codec checks the destination key. An extra cannot impersonate
    /// main by naming its own key as the computer. An inherited link also
    /// has a locally authenticated computer and immutable target.
    private func acceptsRoute(_ operation: AssistantOperation, from device: LinkDevice) -> Bool {
        switch operation.action {
        case .create, .edit, .delete, .enroll:
            return membership == nil && device.association == nil
        case .pick:
            if let association = device.association {
                return association.device == device.key && association.computer == operation.computer
                    && association.target == operation.target
            }
            if let membership { return !operation.target.isMain && operation.target.id == membership.profile }
            return publisher == nil || operation.target.isMain
        }
    }

    /// Whether the phone of a request is still there, and what follows from
    /// it, in one look at the first assistant's list. While that list is
    /// being written nobody can say, so it is looked at again: right after
    /// a look that found it free the next one may be writing. That is no
    /// "no", which would end the connection and leave this request, and
    /// every other one, without its answer. Nothing is done again meanwhile.
    /// The same when `body` has no answer yet, for 2 s: then it is `late`.
    @discardableResult
    private func judged<T>(_ request: PhoneOperationRequest, epoch mine: Int, _ body: (_ there: Bool, _ late: Bool) -> T?) async -> T? {
        let start = DispatchTime.now()
        while true {
            let now = DispatchTime.now()
            let late = now >= start + 2.0
            let last = now >= start + Self.lookSeconds || Task.isCancelled || !started || mine != epoch || (late && shuttingDown)
            let answer = deciding { () -> T? in
                if !last, request.association != nil, let link = machine, !phones(link).unchecked.isEmpty,
                   authority?.busy == true { return nil }
                var allowed = false
                do { allowed = try request.context.validity.look() } catch {
                    if !last { return nil }
                }
                let there = checkedOperationPermission(request, epoch: mine, allowed: allowed) && currentOperation(request, epoch: mine)
                return body(there, late || last)
            }
            if answer != nil || last { return answer }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// How long a list that stays in use is waited for.
    private static let lookSeconds = 30.0

    private func checkedOperationPermission(_ request: PhoneOperationRequest, epoch mine: Int, allowed: Bool) -> Bool {
        let validity = request.context.validity
        if !allowed, mine == epoch, machine?.wipeGeneration == request.context.wipeGeneration,
           request.association != nil || liveRequests.contains(where: { $0.validity === validity }) {
            // A started Link receipt whose handler lost authority needs
            // recovery if this device is still paired or becomes visible again.
            interrupted.insert(request.context.device.hex)
        }
        return allowed
    }

    private func currentOperation(_ request: PhoneOperationRequest, epoch mine: Int) -> Bool {
        let context = request.context
        guard started, mine == epoch, usable(), let link = machine,
              link.assistant == request.assistant, secret?.publicKey == request.assistant,
              link.wipeGeneration == context.wipeGeneration, !context.validity.isRevoked,
              liveRequests.contains(where: { $0.validity === context.validity && $0.device == context.device.hex
                  && $0.pairing == context.pairingGeneration && $0.id == context.requestID }),
              link.isAuthorized(context.device, pairing: context.pairingGeneration) else {
            if mine == epoch, request.association != nil { interrupted.insert(context.device.hex) }
            return false
        }
        return true
    }

    /// The `provider_result` of a provider request (stage S9a): no free
    /// text, a closed code, the masked state.
    static func providerReply(_ id: String, _ result: PhoneProviderResult) -> ControlMessage? {
        var members: [LinkJSON.Member] = [.init("id", .string(id)), .init("ok", .bool(result.ok)), .init("code", .string(code(result.code)))]
        if let status = result.status, status == "applied" || status == "pending" { members.append(.init("status", .string(status))) }
        if let state = result.state, state.members != nil { members.append(.init("state", state)) }
        return try? ControlMessage(.providerResult, members)
    }

    /// A provider request ended: its `provider_result` goes into the
    /// requesting phone's numbered stream, then its record (with a key) or
    /// its receipts (without) are settled. A link that is not the one the
    /// request was admitted under is not told: the next start finds the
    /// request begun and settles it `uncertain`; nothing runs twice.
    private func finishProviderRequest(_ item: LinkInboundItem, _ result: PhoneProviderResult, epoch mine: Int, once: RequestOnce,
                                       validity: PhoneRequestValidity, allowed: Bool) {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        // (Once, as `finishRequest`.)
        if once.done { return }
        once.done = true
        requestsInFlight -= 1
        liveRequests.removeAll { $0.validity === validity }
        guard allowed, !validity.isRevoked else {
            if mine == epoch, membership != nil { interrupted.insert(item.device.hex) }
            return
        }
        guard started, mine == epoch, usable(), var link = machine else {
            recoverSoon = true
            return
        }
        let reply = Self.providerReply(item.itemID, result)
        let outcome = ItemOutcome.result(ok: result.ok, code: Self.code(result.code))
        let effects = item.receipts.isEmpty
            ? link.finishRequest(item, outcome: outcome, reply: reply, now: clock.now(), entropy: &entropy)
            : link.finishEffect(item, outcome: outcome, reply: reply, now: clock.now(), entropy: &entropy)
        machine = link
        run(effects)
    }

    /// The answer to a `server_check`: a numbered `provider_result` to the
    /// asking phone alone, only under the link, the wipe and the pairing it
    /// was asked under (a check read across a stop, a recovery, a wipe or a
    /// new pairing of that phone is dropped: the phone asks again).
    private func answerCheck(_ item: LinkInboundItem, _ result: PhoneProviderResult, context: PhoneRequestContext, epoch mine: Int) {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard started, mine == epoch, usable(), var link = machine, context.validity.isValid,
              context.wipeGeneration == link.wipeGeneration,
              link.devices.contains(where: { LinkText.same($0.key.hex, context.device.hex) && $0.pairingGeneration == context.pairingGeneration }),
              let reply = Self.providerReply(item.itemID, result),
              let effects = try? link.post(.control(reply), to: .only(context.device), now: clock.now(), entropy: &entropy) else {
            checksDropped += 1
            return
        }
        machine = link
        checksAnswered += 1
        run(effects)
    }

    /// The context a request is handled with: made now, from the link as it
    /// admitted the request. Nil when its phone is not paired.
    private func requestContext(of item: LinkInboundItem, in link: AssistantLink, operation: AssistantOperation? = nil,
                                route: PhoneRequestValidity? = nil, discovery: ControlMessage? = nil) -> PhoneRequestContext? {
        guard let device = link.devices.first(where: { LinkText.same($0.key.hex, item.device.hex) }) else { return nil }
        let permission = authority?.permission(device, wipe: link.wipeGeneration, request: true)
        guard device.association == nil || permission != nil else { return nil }
        let validity = PhoneRequestValidity(permission: permission)
        var enrollment: AssistantOperation?
        if route?.isValid == true, publisher != nil, let op = operation,
           case .enroll = op.action { enrollment = op }
        var context = PhoneRequestContext(device: item.device, requestID: item.itemID,
                                          pairingGeneration: device.pairingGeneration, wipeGeneration: link.wipeGeneration, validity: validity)
        let connection = enrollmentConnections[item.device.hex]
        let directory = discovery.map(AssistantDiscovery.wantsDirectory) == true && membership == nil
        let hosts = configuration.production && discovery.flatMap(PhonePickerHosts.exact)?.context.target.key == link.assistant
        let extraRead = configuration.production && membership != nil &&
            (hosts || discovery.map { (try? AssistantDiscovery.pickerRequest(id: context.requestID)) == $0 } == true)
        let manager = (directory || hosts || extraRead) ? carriers as? ConversationManager : nil
        let admission = manager?.settingsWriterStorage?.renameAdmission.ticket()
        var admitted: AdmittedEnrollment?
        if let enrollment, let receipt = item.receipts.first, let connection, let route {
            admitted = admitEnrollment(enrollment, &context, receipt: receipt, device: device, link: link,
                                       connection: connection, route: route)
        }
        var inquiry: PhoneInquiry?
        if let route, let discovery, let connection, !connection.isRevoked, !route.isRevoked,
           discovery.type == .stateGet, !discovery.carriesSecret, item.requestClass == .inquiry,
           let id = discovery.requestID, LinkText.same(id, context.requestID),
           AssistantDiscovery.wantsPicker(discovery) || (hosts && manager != nil && admission != nil) ||
               (AssistantDiscovery.wantsDirectory(discovery) && membership == nil && device.association == nil),
           inquiryAdmitted, device.pairingGeneration > 0, device.wipeAcknowledged == link.wipeGeneration,
           link.isAuthorized(device.key, pairing: device.pairingGeneration), secret?.publicKey == link.assistant {
            let main = membership == nil && device.association == nil && AssistantProfile.isDefault
            let extra: PhoneExtraPicker.Pin?
            if extraRead, let manager, let writer = manager.settingsWriterStorage, manager.canBeginPhonePicker {
                extra = PhoneExtraPicker.Pin(manager, writer: writer, assistant: link.assistant)
            } else { extra = nil }
            inquiry = PhoneInquiry(service: self, message: discovery, epoch: epoch, assistant: link.assistant,
                                   device: device, extra: extra, context: context, connection: connection, route: route,
                                   admission: admission, pickerLaunch: .picker(production: configuration.production, main: main))
            if extraRead {
                if extra == nil || admission == nil { inquiry?.lifetime.revoke() }
            } else if let manager, !manager.canBeginPhoneDiscovery { inquiry?.lifetime.revoke() }
            context.inquiry = inquiry
        }
        liveRequests.append((item.device.hex, device.pairingGeneration, validity, enrollment, item.itemID,
                             connection, route, inquiry, admitted?.submission, nil, admitted?.main))
        return context
    }

    private typealias AdmittedEnrollment = (submission: (ReceiptKey, PhoneRequestValidity), main: MainEnrollment?)

    /// Nil when something is in the way of an enrollment just now.
    private func admitEnrollment(_ enrollment: AssistantOperation, _ context: inout PhoneRequestContext, receipt: ReceiptKey,
                                 device: LinkDevice, link: AssistantLink, connection: PhoneRequestValidity,
                                 route: PhoneRequestValidity) -> AdmittedEnrollment? {
        guard let manager = carriers as? ConversationManager, inquiryAdmitted, manager.canBeginPhoneDiscovery,
              let admission = manager.settingsWriterStorage?.renameAdmission.ticket(),
              device.wipeAcknowledged == link.wipeGeneration else { return nil }
        let validity = context.validity
        let session: PhoneEnrollmentSession?
        let delivery: PhonePermission?
        if configuration.production, AssistantProfile.isDefault, membership == nil, device.association == nil,
           manager.mainEnrollmentReady, let last = heard[device.key.hex], let monitor = manager.upgradeMonitorTask,
           let (state, hosted) = HostContext.directoryLaunch {
            let original = PhoneEnrollmentSession(device: device, epoch: epoch, connection: connection, route: route,
                expires: last.adding(seconds: AssistantLink.presenceSeconds), launch: .enrollment(state, hosted: hosted))
            session = original
            delivery = PhonePermission(check: { [clock] in
                !HostExitPlan.closing && !monitor.isCancelled && admission.current && original.connected(at: clock.now())
            })
        } else {
            session = nil
            delivery = nil
        }
        let lifetime = PhoneRequestValidity(permission: PhonePermission(check: {
            [weak validity, weak connection, weak route] in
            validity?.isRevoked == false && connection?.isRevoked == false &&
                route?.isRevoked == false && admission.current && delivery?.allows() != false
        }))
        context.enrollment = lifetime
        var main: MainEnrollment?
        if let session, let delivery, delivery.allows(),
           let pin = try? PhoneOperationActivation.Enrollment.capture(enrollment, context: context,
               number: receipt.number, computer: link.assistant, session: session) {
            main = MainEnrollment(session, delivery: delivery, pin: pin)
        }
        return (submission: (receipt, lifetime), main: main)
    }

    private func recentlyHeard(_ device: String) -> Bool {
        guard let last = heard[device] else { return false }
        return last.adding(seconds: AssistantLink.presenceSeconds) >= clock.now()
    }

    // Used inside the original Link decision as well as on the tick.
    // Leave the process switch and retained membership to the outer check.
    private var inquiryAdmitted: Bool {
        guard started, !recoverSoon, grantTransition == nil, pause == nil, filesKnown,
              let carriers, carriers.phoneIntakeIsOpen, carriers.phonePairingIsAdmitted,
              set != nil, relaysUp > 0 else { return false }
        if let manager = carriers as? ConversationManager {
            return manager.phoneLink === self && (manager.channels[.phone] as? PhoneLinkService) === self
        }
        return true
    }

    /// Call outside any authority or file lock. A mismatched candidate
    /// cannot revoke the real callback. Loss of its own authority is final.
    func registeredInquiry(_ message: ControlMessage, context: PhoneRequestContext,
                           carriers owner: PhoneLinkCarriers) -> PhoneInquiry? {
        guard !Task.isCancelled, let inquiry = context.inquiry, carriers === owner,
              let entry = liveRequests.first(where: { $0.validity === context.validity }),
              entry.inquiry === inquiry, entry.device == context.device.hex,
              entry.pairing == context.pairingGeneration, inquiry.wipe == context.wipeGeneration,
              LinkText.same(entry.id, context.requestID), inquiry.message == message else { return nil }
        // Resolve the original retained permission before beginning a
        // fresh Link decision. Neither lock scope crosses a suspension.
        guard inquiry.lifetime.isValid, inquiry.epoch == epoch, inquiryAdmitted,
              !configuration.production || PhoneExperiment.isEnabled(),
              let connection = entry.connection, enrollmentConnections[entry.device] === connection,
              let route = entry.route, !route.isRevoked, let link = machine,
              link.assistant == inquiry.assistant, secret?.publicKey == inquiry.assistant,
              link.wipeGeneration == inquiry.wipe, context.validity.isValid,
              deciding({
                  isConnected(context.device) && link.isAuthorized(context.device, pairing: entry.pairing)
                      && link.devices.contains { $0.key == context.device && $0.pairingGeneration == entry.pairing
                          && $0.association == inquiry.association && $0.pairedAt == inquiry.device.pairedAt
                          && $0.wipeAcknowledged == inquiry.wipe }
              }), inquiry.lifetime.isValid else {
            inquiry.lifetime.revoke()
            return nil
        }
        return inquiry
    }

    /// Runs a phone's request. A lock that is busy for an instant is waited
    /// out before the work and before its answer, which is final only while
    /// the second value is true.
    private static func handled<R>(_ validity: PhoneRequestValidity, code: KeyPath<R, String>, busy: R,
                                   _ work: @MainActor () async -> R) async -> (R, Bool) {
        guard await validity.settled() else { return (busy, false) }
        let result = await work()
        let allowed = await validity.settled()
        // Still allowed, so the work met a busy lock and stopped there.
        return (allowed && result[keyPath: code] == "revoked" ? busy : result, allowed)
    }

    private static func provider(_ message: ControlMessage, context: PhoneRequestContext,
                                 carriers: PhoneLinkCarriers?) async -> (PhoneProviderResult, Bool) {
        await handled(context.validity, code: \.code, busy: .refused("busy")) {
            await carriers?.runPhoneProviderRequest(message, context: context) ?? .refused(unsupportedCode)
        }
    }

    /// One request's end is given to the link once: a request that gives
    /// it early (`deliver`) is not given it again at its return.
    @MainActor
    private final class RequestOnce {
        var done = false
    }

    /// A request ended: its `result` goes into the requesting phone's
    /// numbered stream, then its receipts are settled (`finishEffect`). A
    /// link that is not the one the request was admitted under (a stop, a
    /// recovery, a failed save meanwhile) is not told: the recovery finds
    /// the receipts begun and settles them `uncertain`; nothing runs twice.
    private func finishRequest(_ item: LinkInboundItem, _ result: PhoneRequestResult, epoch mine: Int, once: RequestOnce,
                               validity: PhoneRequestValidity, allowed: Bool) {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard !once.done else { return }
        once.done = true
        requestsInFlight -= 1
        liveRequests.removeAll { $0.validity === validity }
        guard allowed, !validity.isRevoked else {
            if mine == epoch, membership != nil { interrupted.insert(item.device.hex) }
            return
        }
        guard started, mine == epoch, usable(), var link = machine else {
            recoverSoon = true
            return
        }
        let reply = try? ControlMessage(.result, [
            .init("id", .string(item.itemID)), .init("ok", .bool(result.ok)), .init("code", .string(Self.code(result.code))),
            .init("lines", .array(Self.boundedLines(result.lines).map { .string($0) })),
        ])
        let effects = link.finishEffect(item, outcome: .result(ok: result.ok, code: Self.code(result.code)), reply: reply,
                                        now: clock.now(), entropy: &entropy)
        machine = link
        run(effects)
    }

    /// The `state` for a `state_get`, sent to the asking phone alone, and
    /// only to the link and the pairing it was asked under: a state read
    /// across a stop, a recovery, a wipe or a new pairing of that phone is
    /// dropped (the phone asks again). True when it was given to the relays;
    /// `departure` then says how that went.
    @discardableResult
    private func answer(_ state: ControlMessage?, context: PhoneRequestContext, epoch mine: Int,
                        hosts: PhonePermission? = nil, pickerLaunch: PhoneOperationActivation.Launch = .standard,
                        extraDelivery: PhonePermission? = nil, directory: PhonePermission? = nil,
                        departure: Departure? = nil) -> Bool {
        guard context.validity.isValid else { statesDropped += 1; return false }
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard let state, !state.has("grant"),
              !configuration.production ||
                (state.value("sections")?.member("assistants")?.member("computer") != nil) == (directory != nil),
              (state.value("sections")?.member("hosts")?.member("proposed") != nil) == (hosts != nil),
              started, mine == epoch, usable(), let link = machine, !context.validity.isRevoked,
              link.wipeGeneration == context.wipeGeneration,
              link.devices.contains(where: { LinkText.same($0.key.hex, context.device.hex) && $0.pairingGeneration == context.pairingGeneration }),
              let effects = try? link.unnumbered(state, to: context.device, now: clock.now()) else {
            statesDropped += 1
            return false
        }
        if let permission = directory ?? hosts ?? extraDelivery {
            guard configuration.production, let last = heard[context.device.hex],
                  effects.count == 1, case .transmit(let transmission) = effects[0],
                  transmission.recipient == context.device, let inquiry = context.inquiry,
                  (membership == nil) == (inquiry.extra == nil),
                  link.devices.contains(where: {
                      $0.key == context.device && $0.pairingGeneration == context.pairingGeneration &&
                      $0.association == inquiry.association && $0.pairedAt == inquiry.device.pairedAt &&
                      $0.wipeAcknowledged == context.wipeGeneration
                  }),
                  (hosts == nil && directory == nil) || inquiry.lifetime.isValid,
                  !Task.isCancelled else { statesDropped += 1; return false }
            let until = last.adding(seconds: AssistantLink.presenceSeconds)
            let picker = PhonePermission(handoff: { [clock] send in clock.now() <= until && permission.handoff(send) })
            guard transmit(transmission, picker: departure?.watched(picker) ?? picker, handed: departure?.handed) else {
                statesDropped += 1
                return false
            }
        } else {
            guard effects.count == 1, case .transmit(let transmission) = effects[0] else { statesDropped += 1; return false }
            var permission: PhonePermission?
            if case .mainPicker = pickerLaunch { permission = PhonePermission(check: { pickerLaunch.current }) }
            guard transmit(transmission, picker: departure?.watched(permission) ?? permission, handed: departure?.handed) else {
                statesDropped += 1
                return false
            }
        }
        statesAnswered += 1
        return true
    }

    // MARK: The list of assistants and the AI choices

    private var listWatch = PhoneListWatch()
    /// Of this one only the hints are used: for phones that asked for the
    /// AI choices and got none.
    private var choiceWatch = PhoneListWatch()
    private var missNoted: [String: LinkTime] = [:]

    /// How long a question is tried again before the phone gets the answer
    /// without the list or the AI choices.
    private static let trySeconds = 3.0
    /// How often the answer to one question may leave, whatever is reported
    /// of it: once, and once more if it seems not to be on its way.
    private static let sendings = 2

    /// One answer on its way out. Just before it leaves, its permission is
    /// looked at once more, and a file that is busy at that instant stops it.
    final class Departure: @unchecked Sendable {
        private let lock = NSLock()
        private var gone = false
        private let reports: AsyncStream<Bool>
        private let report: AsyncStream<Bool>.Continuation
        /// The list it carries. Read and written on the main actor only.
        var list: ControlMessage?

        init() { (reports, report) = AsyncStream<Bool>.makeStream() }

        /// The last look let it go.
        var left: Bool { lock.withLock { gone } }
        private func leaves() { lock.withLock { gone = true } }

        func watched(_ permission: PhonePermission?) -> PhonePermission {
            PhonePermission(handoff: { [self] send in
                guard let permission else {
                    leaves()
                    send()
                    return true
                }
                return permission.handoff {
                    self.leaves()
                    send()
                }
            })
        }

        var handed: RelaySet.Taken {
            return { [report] taken in
                report.yield(taken)
                report.finish()
            }
        }

        /// Nil when nobody said it in time: then it may have gone out. The
        /// last try can begin just before the deadline, so it gets a second.
        func taken(by deadline: DispatchTime) async -> Bool? {
            let now = DispatchTime.now()
            let rest: UInt64 = deadline > now ? deadline.uptimeNanoseconds - now.uptimeNanoseconds : 0
            let limit = Task { [report] in
                try? await Task.sleep(nanoseconds: max(rest, 1_000_000_000))
                report.finish()
            }
            defer { limit.cancel() }
            for await taken in reports { return taken }
            return nil
        }
    }

    private func endQuestion(_ question: PhoneRequestContext) {
        for entry in liveRequests where entry.validity === question.validity { entry.inquiry?.lifetime.revoke() }
        liveRequests.removeAll { $0.validity === question.validity }
        requestsInFlight -= 1
    }

    /// Answers a question for the list. A change, a settings save or another
    /// question can be in the way for a moment, and nothing is held between
    /// two tries, so that it can finish. Reading twice is harmless.
    private func answerDirectory(_ message: ControlMessage, _ question: PhoneRequestContext, epoch mine: Int,
                                 manager: ConversationManager) async {
        let phone = question.device.hex
        defer { endQuestion(question) }
        let deadline = DispatchTime.now() + Self.trySeconds
        var original: ControlMessage?
        var left = 0
        while true {
            if let end = ended(question, of: nil, epoch: mine, manager: manager) {
                manager.phoneDiscovery.obstacle = end
                break
            }
            if let name = manager.phoneDiscoveryObstacle ?? manager.mainWorkObstacle {
                manager.phoneDiscovery.obstacle = name
            } else if let asked = askAgain(message, question, manager: manager) {
                manager.phoneDiscovery.obstacle = "question not admitted"
                let departure = Departure()
                original = await manager.phoneState(message, context: asked) { result, permission in
                    // The writer and this very try must both still be
                    // registered when the list is handed over.
                    guard self.currentPickerReply(asked, epoch: mine, list: true),
                          asked.inquiry?.lifetime.isValid == true,
                          self.answer(result, context: asked, epoch: mine, directory: permission, departure: departure)
                    else { return false }
                    departure.list = result
                    return true
                }
                if let list = departure.list {
                    let taken = await departure.taken(by: deadline)
                    if taken == true {
                        listTold(list, for: message, to: phone)
                        return
                    }
                    if taken == nil { left = Self.sendings } else if departure.left { left += 1 }
                    manager.phoneDiscovery.obstacle = "sending the list"
                }
            } else {
                manager.phoneDiscovery.obstacle = "phone link not ready"
            }
            guard DispatchTime.now() < deadline, left < Self.sendings else { break }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        let obstacle = manager.phoneDiscovery.obstacle
        if obstacle != Self.phoneGone { listWatch.missed(by: phone, tick: ticks) }
        noteMissing("list of assistants", obstacle)
        // After the last sending the list may still arrive.
        guard left < Self.sendings, await question.validity.settled() else { return }
        if original == nil { original = await PhoneStateSnapshot.build(manager, request: message, context: question) }
        answer(original, context: question, epoch: mine)
    }

    /// The same for the AI choices, in the first assistant and in the
    /// others. They come in an answer of their own, so nothing else waits
    /// for them.
    private func answerChoices(_ message: ControlMessage, _ question: PhoneRequestContext, of association: LinkAssociation?,
                               epoch mine: Int, manager: ConversationManager) async {
        let phone = question.device.hex
        defer { endQuestion(question) }
        let deadline = DispatchTime.now() + Self.trySeconds
        var original: ControlMessage?
        var left = 0
        var obstacle = ""
        while true {
            if let end = ended(question, of: association, epoch: mine, manager: manager) {
                obstacle = end
                break
            }
            obstacle = "phone link not ready"
            if let name = manager.phonePickerObstacle {
                obstacle = name
            } else if let asked = askAgain(message, question, manager: manager) {
                let state = await manager.phoneState(message, context: asked)
                if state?.value("sections")?.member("providers")?.member("picker") == nil {
                    original = state
                    obstacle = manager.phonePickerObstacle ?? manager.phoneDiscovery.pickerObstacle
                } else if let inquiry = asked.inquiry, currentPickerReply(asked, epoch: mine),
                          membership == nil || inquiry.delivery.permission != nil {
                    let departure = Departure()
                    if answer(state, context: asked, epoch: mine, pickerLaunch: inquiry.pickerLaunch,
                              extraDelivery: inquiry.delivery.permission, departure: departure) {
                        let taken = await departure.taken(by: deadline)
                        if taken == true {
                            choiceWatch.got(phone)
                            return
                        }
                        if taken == nil { left = Self.sendings } else if departure.left { left += 1 }
                    }
                    obstacle = "sending them"
                } else {
                    obstacle = "question no longer registered"
                }
            }
            guard DispatchTime.now() < deadline, left < Self.sendings else { break }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        if obstacle != Self.phoneGone { choiceWatch.missed(by: phone, tick: ticks) }
        noteMissing("AI choices", obstacle)
        guard left < Self.sendings, await question.validity.settled() else { return }
        if original == nil { original = await PhoneStateSnapshot.build(manager, request: message, context: question) }
        answer(original, context: question, epoch: mine)
    }

    /// Such a phone is not told to ask again.
    private static let phoneGone = "the phone was removed or its data deleted"

    /// What has ended a question for certain, for the log. Nil while it can
    /// still be answered.
    private func ended(_ question: PhoneRequestContext, of association: LinkAssociation?, epoch mine: Int,
                       manager: ConversationManager) -> String? {
        guard started, !Task.isCancelled, PhoneExperiment.isEnabled(), !manager.upgradeShutdown.exiting,
              !HostQuit.shared.sealed, !HostExitPlan.closing else { return "this assistant is stopping" }
        guard mine == epoch, let link = machine else { return "the phone link was read again" }
        let now = phones(link)
        guard link.wipeGeneration == question.wipeGeneration, (now.allowed + now.unchecked).contains(where: {
            $0.key == question.device && $0.pairingGeneration == question.pairingGeneration && $0.association == association
        }) else { return Self.phoneGone }
        guard !question.validity.isRevoked else { return "its permission ended" }
        guard let entry = liveRequests.first(where: { $0.validity === question.validity }),
              Self.pickerRouteCurrent(connection: entry.connection, current: enrollmentConnections[entry.device],
                                      route: entry.route) else { return "the phone has a new connection" }
        return nil
    }

    /// The same question with a fresh admission. The one before ended with
    /// whatever stood in its way.
    private func askAgain(_ message: ControlMessage, _ question: PhoneRequestContext,
                          manager: ConversationManager) -> PhoneRequestContext? {
        guard inquiryAdmitted, recentlyHeard(question.device.hex), let link = machine,
              link.assistant == secret?.publicKey,
              let index = liveRequests.firstIndex(where: { $0.validity === question.validity }),
              let connection = liveRequests[index].connection, let route = liveRequests[index].route,
              let device = link.devices.first(where: { $0.key == question.device }),
              device.wipeAcknowledged == link.wipeGeneration,
              let writer = manager.settingsWriterStorage else { return nil }
        let main = membership == nil
        let extra = main ? nil : PhoneExtraPicker.Pin(manager, writer: writer, assistant: link.assistant)
        guard main || extra != nil else { return nil }
        liveRequests[index].inquiry?.lifetime.revoke()
        var asked = question
        let inquiry = PhoneInquiry(service: self, message: message, epoch: epoch, assistant: link.assistant,
                                   device: device, extra: extra, context: question, connection: connection, route: route,
                                   admission: writer.renameAdmission.ticket(),
                                   pickerLaunch: .picker(production: true, main: main))
        liveRequests[index].inquiry = inquiry
        asked.inquiry = inquiry
        return asked
    }

    /// One line a minute at most for each condition, and nothing else in it.
    private func noteMissing(_ what: String, _ why: String) {
        let line = "\(what) \(why)"
        if let last = missNoted[line], last.adding(seconds: 60) > clock.now() { return }
        missNoted[line] = clock.now()
        print("[ConversationManager] Phone app: a phone got no \(what) (\(why)).")
    }

    /// It may have been a question, and it can't be opened any more.
    private func noteUnopened(_ event: RelaySetEvent) {
        if case .wrap(_, _, let live) = event, live { noteMissing("answer", "the phone link was read again") }
    }

    private func listTold(_ reply: ControlMessage, for message: ControlMessage, to phone: String) {
        guard let key = secret?.publicKey,
              let directory = try? AssistantDiscovery.directory(in: reply, for: message, main: key) else { return }
        if listWatch.told(directory, to: phone) { listWatch.owe(presentPhones.filter { $0 != phone }, tick: ticks) }
    }

    private var presentPhones: Set<String> {
        Set((machine?.devices ?? []).filter { isConnected($0.key) }.map { $0.key.hex })
    }

    /// Every tick, for the first assistant only.
    private func watchList() {
        guard configuration.production, publisher != nil, let manager = carriers as? ConversationManager,
              let key = secret?.publicKey else { return }
        let present = presentPhones
        guard !present.isEmpty else { return }
        if listWatch.wantsLook(tick: ticks), let now = listWatch.look(main: key), listWatch.saw(now) {
            listWatch.owe(present, tick: ticks)
        }
        giveListHints(manager, to: present)
    }

    /// A phone asks as soon as it is told, so it is told when there is a
    /// list to get, not before.
    private func giveListHints(_ manager: ConversationManager, to present: Set<String>) {
        let phones = listWatch.due(among: present, tick: ticks)
        guard !phones.isEmpty, manager.phoneDiscoveryObstacle == nil, manager.mainWorkObstacle == nil,
              PhoneOperationActivation.Launch.picker(production: true, main: true).currentDirectory else { return }
        guard let source = try? DirectoryObservations.Owner(manager, nonblocking: true).prepare(),
              let roster = try? MachineDirectory().status(), (try? source.inputs(roster)) != nil else {
            // This reads the settings, so not at every tick.
            return listWatch.owe(phones, tick: ticks + PhoneListWatch.retryTicks)
        }
        listWatch.hint(phones)
        sendStateChanged(to: phones)
    }

    /// Every tick, in every assistant: a phone that got no AI choices is
    /// told once they can be read again. It asks then.
    private func giveChoiceHints() {
        guard configuration.production, let manager = carriers as? ConversationManager else { return }
        // As before an answer: still paired, and nothing of it left to delete.
        let able = (machine?.devices ?? []).filter { isConnected($0.key) && $0.wipeAcknowledged == machine?.wipeGeneration }
        let phones = choiceWatch.due(among: Set(able.map { $0.key.hex }), tick: ticks)
        guard !phones.isEmpty, manager.phonePickerObstacle == nil,
              (try? PhonePrivateFile.lock(StoragePaths.configRoot.appendingPathComponent("secrets.lock"))) != nil else { return }
        choiceWatch.hint(phones)
        sendStateChanged(to: phones)
    }

    /// Ephemeral: "an open page should read `state` again", to the phones
    /// heard in the last two minutes (plan §3.8). A lost one is lost.
    func sendStateChanged(to phones: Set<String>? = nil) {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard started, usable(), let link = machine, let message = try? ControlMessage(.stateChanged, []) else { return }
        for device in link.devices where isConnected(device.key) && phones?.contains(device.key.hex) != false {
            guard let effects = try? link.unnumbered(message, to: device.key, now: clock.now()) else { continue }
            for case .transmit(let transmission) in effects { transmit(transmission) }
            stateHints += 1
        }
    }
    private var stateHints = 0

    // MARK: Working or free

    /// What this assistant does now, as far as this link was told.
    private var working: Bool?
    /// What the phones were last told of it.
    private var workSaid: Bool?
    private var workLook: Task<Void, Never>?

    /// A task began or ended. Only noted here: the phones are told in a step
    /// of its own, so nothing in it can delay or fail the turn. An end waits
    /// a second, so a task that begins right after another shows as one.
    func workChanged(_ now: Bool) {
        working = now
        workLook?.cancel()
        workLook = Task { [weak self] in
            if !now { try? await Task.sleep(nanoseconds: 1_000_000_000) }
            guard !Task.isCancelled, let self else { return }
            self.workLook = nil
            self.sayWork()
        }
    }

    /// Ephemeral and without content, to the phones heard in the last two
    /// minutes and those whose app is open, however quiet. A lost one is
    /// lost: a phone that shows a task asks about it from time to time.
    /// While the files are not known, a later tick tries again.
    private func sayWork() {
        guard let working, working != workSaid, workLook == nil, started, usable(), let link = machine,
              let message = try? ControlMessage(.status, [.init("state", .string(working ? "working" : "idle"))]) else { return }
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        workSaid = working
        let now = phones(link)
        for device in now.allowed + now.unchecked where isConnected(device.key) || delivery.isOpen(device.key) {
            guard let effects = try? link.unnumbered(message, to: device.key, now: clock.now()) else { continue }
            for case .transmit(let transmission) in effects { transmit(transmission) }
        }
    }

    /// After a change, whatever its outcome. The phones are told now, or at
    /// a later tick if the list can't be read yet. The first extra also
    /// needs the record of phones before it can be shown.
    func assistantsChanged() {
        if let key = secret?.publicKey { refreshMembership(key: key) }
        guard configuration.production, let manager = carriers as? ConversationManager,
              let key = secret?.publicKey else { return sendStateChanged() }
        // Told now, so not once more by the next look.
        if let now = listWatch.look(main: key) { _ = listWatch.saw(now) }
        let present = presentPhones
        listWatch.owe(present, tick: ticks)
        giveListHints(manager, to: present)
    }

    /// What a request's answer may carry: the closed schema's limits
    /// (`code` a token of at most 32 bytes; at most 200 lines of at most
    /// 4,096 bytes), and one wrap for the whole result (the lines are cut,
    /// with a last line that says so, rather than the result lost).
    static func code(_ code: String) -> String {
        let allowed = code.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "_.-".unicodeScalars.contains($0)) }
        return allowed && !code.isEmpty && code.utf8.count <= 32 ? code : "error"
    }

    static let maximumResultBytes = 20_000

    static func boundedLines(_ lines: [String]) -> [String] {
        var out: [String] = []
        var total = 0
        for (index, line) in lines.enumerated() {
            var piece = line
            while piece.utf8.count > 4_000 { piece.removeLast() }
            if out.count == 199 || total + piece.utf8.count > maximumResultBytes {
                out.append("… \(lines.count - index) more line\(lines.count - index == 1 ? "" : "s") on the computer")
                return out
            }
            out.append(piece)
            total += piece.utf8.count
        }
        return out
    }

    var requestsInFlightForTesting: Int { requestsInFlight }
    var requestsRevokedForTesting: Int { requestsRevoked }
    var liveRequestsForTesting: Int { liveRequests.count }
    var stateCountsForTesting: (answered: Int, dropped: Int, hints: Int) { (statesAnswered, statesDropped, stateHints) }
    var checkCountsForTesting: (answered: Int, dropped: Int) { (checksAnswered, checksDropped) }
    var boundNoticeCountsForTesting: (sent: Int, refused: Int) { (boundNoticesSent, boundNoticesRefused) }
    var boundNoticesDeferredForTesting: Int { boundNoticesDeferred }

    // MARK: Delivery supervision (stage S11): records, pings, relays

    /// Capture the lifetime of the work as well as the entire registration.
    /// A legacy replacement can change just the route in the same second.
    func pingIsCurrent(_ registration: PhonePushRegistration) -> @MainActor @Sendable () -> Bool {
        let mine = epoch
        let wipe = machine?.wipeGeneration
        return { [weak self] in
            guard let self, self.started, self.epoch == mine, self.usable(), let link = self.machine,
                  link.wipeGeneration == wipe,
                  let device = link.devices.first(where: { LinkText.same($0.key.hex, registration.key) }),
                  device.pairingGeneration == registration.pairing else { return false }
            return self.delivery.registration(for: device) == registration
        }
    }

    /// A supervised text was written: its record, from the counters that
    /// moved in its commit (one number per phone it went to: its last).
    private func superviseWritten(_ text: String, mid chosen: String?, before: [String: Int64], in link: AssistantLink, rumors: [String]) {
        var phones: [PhoneRecipient] = []
        let now = self.phones(link)
        for device in now.allowed + now.unchecked {
            guard let earlier = before[device.key.hex], device.counter > earlier else { continue }
            phones.append(PhoneRecipient(key: device.key.hex, pairing: device.pairingGeneration, number: device.counter))
        }
        let mid = chosen ?? LinkHex.encode(entropy.nextBytes(8))
        delivery.supervise(
            mid: mid, text: text, at: clock.now(), phones: phones, wipe: link.wipeGeneration, rumors: rumors,
            set: rumors.isEmpty || set == nil ? 0 : setsMade)
    }

    /// One look of the tick: the records (picked up, due, handed), the
    /// pings, the 2-minute looks, the relay state and the relays' health.
    private func superviseDelivery() {
        guard pause == nil, filesKnown, let link = machine else { return }
        let now = clock.now()
        let (devices, unchecked) = phones(link)
        let possible = carriers?.phoneFallbackIsPossible ?? false
        delivery.reloadRecordsIfUnknown()
        delivery.review(now: now, devices: devices + unchecked, wipe: link.wipeGeneration, telegram: possible) { text in
            self.carriers?.handPhoneFallback(text)
        }
        let pings = delivery.pings(now: now, devices: devices, heard: heard, endpoint: configuration.pushEndpoint != nil)
        if let endpoint = configuration.pushEndpoint {
            let group = loop
            for registration in pings {
                let current = pingIsCurrent(registration)
                Task { [weak self] in
                    guard let self, current(), let key = try? LinkPublicKey(hex: registration.key) else { return }
                    let permission = self.permission(for: key)
                    let ok = await PhonePush.ping(registration, endpoint: endpoint, group: group,
                                                  permission: permission, current: current)
                    self.delivery.notePing(ok: ok)
                }
            }
        }
        if let set {
            let mine = setsMade
            for look in delivery.unacceptedLooks(now: now, set: mine) {
                Task { [weak self] in
                    let accepted = await set.anyAccepted(look.rumors)
                    guard let self, !accepted, self.setsMade == mine, self.set === set else { return }
                    self.delivery.markUnaccepted(look.mid)
                }
            }
        }
        upkeepRelays(again: true)
        refreshRelayHealth()
    }

    private var healthTicks = 0

    private func refreshRelayHealth() {
        healthTicks += 1
        guard let set, !healthLooking, healthTicks % 5 == 1 || relayHealth.isEmpty else { return }
        healthLooking = true
        Task { [weak self] in
            let status = await set.status()
            guard let self else { return }
            self.healthLooking = false
            guard self.set === set else { return }
            self.relayHealth = status.relays.map { ($0.address, $0.up, $0.lastAccepted) }
        }
    }

    /// Selftests: the health is read now.
    func refreshRelayHealthForTesting() async {
        guard let set else { return }
        relayHealth = await set.status().relays.map { ($0.address, $0.up, $0.lastAccepted) }
    }

    /// The addresses the relay set dials: the list, then the addresses
    /// kept for phones that were told them.
    private func dialledAddresses() -> [String] {
        var out = relayAddresses() ?? []
        let now = clock.now()
        // (Codex S11 round 2, R2-2) A farewell address is dialled while a
        // removed phone is still told, whatever its date (as `upkeepRelays`
        // keeps it); not known (no link): dialled.
        let tell = machine?.hasRemovedToTell(now: now) ?? true
        for kept in delivery.relayState?.kept ?? []
        where (kept.until > now.seconds || (kept.reason == "farewell" && tell)) && !out.contains(kept.address) {
            out.append(kept.address)
        }
        return out
    }

    /// A relay address in its canonical form (as `changeRelays` compares,
    /// and the guarded removals' relay digest, 0.2.80).
    func canonicalRelay(_ text: String) -> String { configuration.endpoint(text)?.text ?? text }

    /// The relay list as saved; nil while the file cannot be read.
    var relayList: [String]? { relayAddresses() }

    /// Where pings go (scheme, host and port), if anywhere.
    var pushEndpointText: String? {
        configuration.pushEndpoint.map { $0.base + (configuration.pushSource.map { " (" + $0 + ")" } ?? "") }
    }

    static func settled(_ device: LinkDevice) -> Int64 { max(device.acknowledged, device.floor, device.cutoff) }

    /// Addresses a new list drops while a removed phone is still told so
    /// (it was told them): kept for it. False: the state could not be
    /// saved (nothing may change then).
    private func keepForFarewells(dropping addresses: [String], in link: AssistantLink) -> Bool {
        let now = clock.now()
        guard !addresses.isEmpty, link.hasRemovedToTell(now: now) else { return true }
        guard var state = delivery.relayState else { return false }
        for address in addresses where !state.kept.contains(where: { $0.reason == "farewell" && $0.address == address }) {
            state.kept.append(PhoneKeptRelay(reason: "farewell", address: address, until: now.seconds + AssistantLink.retentionSeconds))
        }
        return delivery.saveRelayState(state)
    }

    enum RelayChange: Equatable {
        case add(String)
        case remove(String)
        case reset
    }

    enum RelayRefusal: Error, Equatable {
        case stopped
        case filesNotKnown
        /// Not a relay address this build dials (production: `wss://`).
        case address
        /// More than 8 (the most a `relays` announcement carries).
        case tooMany
        /// The list would be empty.
        case empty
        case storage
        /// (Codex S11 round 1, R1) The save of the list failed and the
        /// file could not be read back: the change may or may not have
        /// taken effect. Both lists stay dialled (and the phones are told
        /// the new one) until the file says which.
        case notKnown
    }

    /// `briglia phone relays add|remove|reset` (plan §4.5, §12): the list
    /// changes; the paired phones are told on the old set (a numbered
    /// `relays {version, set}`), and the addresses they were told stay
    /// dialled until each of them acknowledged it; a removed phone that is
    /// still told so keeps the addresses it was told (`farewell`).
    ///
    /// Order (each step's failure leaves a set the phones can still be
    /// reached on): the relay state (what is kept, the announcement), then
    /// the list, then the announcement's entry (written by `upkeepRelays`,
    /// which writes it again until it is in the log). Returns the new list.
    func changeRelays(_ change: RelayChange, defaults: [String]) -> Result<[String], RelayRefusal> {
        guard grantTransition == nil else { return .failure(.filesNotKnown) }
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard started else { return .failure(.stopped) }
        guard usable(), let link = machine, let saved = relayAddresses(), var state = delivery.relayState else {
            return .failure(.filesNotKnown)
        }
        guard link.delegatedAssociations.count == link.devices.filter({ $0.association != nil }).count else {
            return .failure(.filesNotKnown)
        }
        let current = saved.isEmpty ? defaults : saved
        // Addresses are compared in their canonical form (a code and an
        // announcement name the same relay however it was written).
        func canonical(_ text: String) -> String { configuration.endpoint(text)?.text ?? text }
        var next = current
        switch change {
        case .add(let text):
            guard let endpoint = configuration.endpoint(text) else { return .failure(.address) }
            if !next.contains(where: { canonical($0) == endpoint.text }) { next.append(endpoint.text) }
        case .remove(let text):
            let gone = canonical(text)
            guard next.contains(where: { canonical($0) == gone }) else { return .success(current) }
            next.removeAll { canonical($0) == gone }
            guard !next.isEmpty else { return .failure(.empty) }
        case .reset:
            next = defaults
        }
        guard next.count <= 8 else { return .failure(.tooMany) }
        guard !next.isEmpty, next.allSatisfy({ configuration.endpoint($0) != nil }) else { return .failure(.address) }
        let custom = change != .reset
        if next.map(canonical) == saved.map(canonical) {
            guard state.custom != custom else { return .success(next) }
            state.custom = custom
            return delivery.saveRelayState(state) ? .success(next) : .failure(.storage)
        }
        let now = clock.now()
        let dropped = saved.filter { old in !next.contains { canonical($0) == canonical(old) } }
        let previous = state
        state.custom = custom
        if !link.devices.isEmpty {
            state.version += 1
            for address in dropped where !state.kept.contains(where: { $0.reason == "announced" && $0.address == address }) {
                state.kept.append(PhoneKeptRelay(reason: "announced", address: address, until: now.seconds + AssistantLink.retentionSeconds))
            }
            state.announcement = PhoneRelayAnnouncement(mid: LinkHex.encode(entropy.nextBytes(8)), version: state.version, set: next, phones: nil)
        }
        if link.hasRemovedToTell(now: now) {
            for address in dropped where !state.kept.contains(where: { $0.reason == "farewell" && $0.address == address }) {
                state.kept.append(PhoneKeptRelay(reason: "farewell", address: address, until: now.seconds + AssistantLink.retentionSeconds))
            }
        }
        guard delivery.saveRelayState(state) else {
            relayChanges.refused += 1
            return .failure(.storage)
        }
        guard (try? disk.saveRelays(next)) != nil else {
            // (Codex S11 round 1, R1) A failed save may have replaced the
            // file: what it holds now decides. The old list: the state goes
            // back (no announcement names a list that is not saved). The
            // new list: the change took effect, and the new state stays.
            // Not readable (or neither): nothing is undone; the addresses
            // the phones know stay kept and dialled and the announcement
            // waits, until a later look at the file settles it
            // (`upkeepRelays`: an announcement that names another list than
            // the one saved ends, and so do the addresses kept for it).
            let outcome: Result<[String], RelayRefusal>
            switch disk.loadRelays() {
            case .value(let found) where found.map(canonical) == saved.map(canonical):
                _ = delivery.saveRelayState(previous)
                outcome = .failure(.storage)
            case .value(let found) where found.map(canonical) == next.map(canonical):
                relayChanges.taken += 1
                outcome = .success(next)
            default:
                outcome = .failure(.notKnown)
            }
            suspendIfUnknown()
            if case .failure = outcome { relayChanges.refused += 1 }
            return outcome
        }
        relayChanges.taken += 1
        // The connections follow the list and what it keeps, before the
        // announcement is written (a set that is replaced drops what it
        // was publishing).
        retire()
        plug()
        upkeepRelays(again: false)
        return .success(next)
    }

    /// The relay state's upkeep: the announcement is written into the log
    /// (again, until it is there), its phones are noted, and it ends when
    /// each phone acknowledged it; kept addresses end with it, with the
    /// last removed phone still told, or at their time. The connections
    /// follow.
    private func upkeepRelays(again: Bool) {
        let decision = self.authority
        decision?.begin()
        defer { decision?.end() }
        guard pause == nil, filesKnown, var link = machine, var state = delivery.relayState else { return }
        // (Nothing kept and nothing announced, the usual case: no file is
        // read.)
        guard state.announcement != nil || !state.kept.isEmpty else { return }
        guard link.delegatedAssociations.count == link.devices.filter({ $0.association != nil }).count else { return }
        // (Codex S11 round 1, R1) While the list cannot be read, nothing is
        // settled: what is kept stays kept and an announcement waits.
        guard let list = relayAddresses() else { return }
        let now = clock.now()
        var changed = false
        if var announcement = state.announcement {
            if announcement.set.map(canonicalRelay) != list.map(canonicalRelay) {
                // (Codex S11 round 2, R2-1) Stale: an uncertain change that
                // did not take effect (the saved list is another one). What
                // an earlier migration kept stays kept: only the addresses
                // of the saved list leave, and an earlier announcement no
                // phone acknowledged yet (its addresses still `announced`)
                // is made again for the list as saved, with a higher
                // version. A stale announcement that already went out keeps
                // its own addresses too (a phone may have adopted it).
                let saved = Set(list.map(canonicalRelay))
                if announcement.phones != nil {
                    for address in announcement.set where !saved.contains(canonicalRelay(address))
                        && !state.kept.contains(where: { $0.reason == "announced" && canonicalRelay($0.address) == canonicalRelay(address) }) {
                        state.kept.append(PhoneKeptRelay(reason: "announced", address: address, until: now.seconds + AssistantLink.retentionSeconds))
                    }
                }
                state.kept.removeAll { $0.reason == "announced" && saved.contains(canonicalRelay($0.address)) }
                if !link.devices.isEmpty, state.kept.contains(where: { $0.reason == "announced" }) {
                    state.version += 1
                    state.announcement = PhoneRelayAnnouncement(mid: LinkHex.encode(entropy.nextBytes(8)), version: state.version, set: list, phones: nil)
                } else {
                    state.announcement = nil
                }
                changed = true
            } else if link.devices.isEmpty {
                // Nobody to tell.
                state.announcement = nil
                changed = true
            } else if announcement.phones == nil {
                if link.owes(messageID: announcement.mid) == true {
                    // In the log already (its numbers were not noted): each
                    // phone's counter now, an upper bound.
                    announcement.phones = link.devices.map {
                        PhoneRecipient(key: $0.key.hex, pairing: $0.pairingGeneration, number: $0.counter)
                    }
                } else if let message = try? ControlMessage(.relays, [
                    .init("version", .integer(announcement.version)), .init("set", .array(announcement.set.map { .string($0) })),
                ]) {
                    let before = counters(link)
                    let failures = disk.failedSaves
                    do {
                        let effects = try link.post(.control(message), to: .everyDevice, now: now, entropy: &entropy, messageID: announcement.mid)
                        machine = link
                        announcement.phones = link.devices.compactMap { device in
                            guard let earlier = before[device.key.hex], device.counter > earlier else { return nil }
                            return PhoneRecipient(key: device.key.hex, pairing: device.pairingGeneration, number: device.counter)
                        }
                        if again { relayChanges.announcedAgain += 1 }
                        run(effects)
                    } catch {
                        machine = link
                        if disk.failedSaves != failures { recoverSoon = true }
                    }
                }
                state.announcement = announcement
                changed = true
            } else if let phones = announcement.phones, phones.allSatisfy({ recipient in
                guard let device = link.devices.first(where: { LinkText.same($0.key.hex, recipient.key) && $0.pairingGeneration == recipient.pairing })
                else { return true }
                return Self.settled(device) >= recipient.number
            }) {
                state.announcement = nil
                changed = true
            }
        }
        // (Codex S11 rounds 1 and 2, R2) While a removed phone is still
        // told (the link's removal records, the same that keep its notice
        // and erase going), every kept address is also a farewell address
        // (that phone may know only it), and a farewell address does not
        // end by its date: it ends at the first pass with no removed phone
        // left to tell. Recomputed at every pass, so a failed save is made
        // good by the next one. (Unreadable link files: no pass runs, so
        // nothing ends.)
        let tell = link.hasRemovedToTell(now: now)
        let announced = state.announcement != nil
        if tell {
            let until = now.seconds + AssistantLink.retentionSeconds
            for kept in state.kept where kept.reason == "announced"
                && !state.kept.contains(where: { $0.reason == "farewell" && $0.address == kept.address }) {
                state.kept.append(PhoneKeptRelay(reason: "farewell", address: kept.address, until: until))
                changed = true
            }
        }
        let count = state.kept.count
        state.kept.removeAll { kept in
            kept.reason == "farewell" ? !tell : (kept.until <= now.seconds || (kept.reason == "announced" && !announced))
        }
        if state.kept.count != count { changed = true }
        if changed { _ = delivery.saveRelayState(state) }
        if set != nil, pause == nil, dialledAddresses() != dialled {
            retire()
            plug()
        }
    }

    // MARK: The inbound core

    private func startDrain() {
        guard !draining else { return }
        draining = true
        Task { [weak self] in await self?.drain() }
    }

    /// Gives the waiting texts to the inbound core, one at a time, in the
    /// order the link admitted them. Before each piece: admitted, and the
    /// files known now. After each suspension: the epoch.
    private func drain() async {
        defer { draining = false }
        while true {
            guard started, usable(), !waiting.isEmpty, let carriers else { return }
            // Routing (S5b): until the assistant's startup recovery has
            // run, a text waits here (the next tick asks again). Nothing
            // is refused and nothing is stored.
            guard carriers.phoneIntakeIsOpen else { return }
            // What came from a phone that cannot be checked now waits here
            // too.
            let unchecked = machine.map { phones($0).unchecked } ?? []
            guard let next = waiting.firstIndex(where: { item in !unchecked.contains { $0.key == item.device } }) else { return }
            let item = waiting.remove(at: next)
            let mine = epoch
            guard admitted(item, epoch: mine) else { continue }
            switch item.kind {
            case .file(let description, let of):
                await takeFile(item, description, inline: nil, attachedTo: of, carriers: carriers, epoch: mine)
                continue
            case .inlineFile(let description, let data, let of):
                await takeFile(item, description, inline: data, attachedTo: of, carriers: carriers, epoch: mine)
                continue
            case .chat, .request:
                break
            }
            guard case .chat(let text) = item.kind, let carrierID = item.carrierID else { continue }
            if carriers.isPhoneSignInAddress(text) {
                await takeSignIn(item, text, carriers: carriers, epoch: mine)
                continue
            }
            // Who the text is copied to if the assistant takes it: the
            // phones that are paired now, as it is handed over (looked at
            // before the wait, not after: a phone paired while the text
            // was inside the assistant gets nothing from before its
            // pairing).
            let audience = machine.map { scope($0) }
            guard admitted(item, epoch: mine, claim: true) else { continue }
            let saved = await carriers.savePhoneCarrierReportingFirst(id: carrierID, text: text, itemID: item.itemID, device: item.device.hex)
            handing = false
            // The link this piece was working for is gone (a stop, a
            // recovery, a failed save meanwhile): nothing is given to the
            // link in memory. Whatever the core stored is found by the
            // recovery asked for here. (The copy for the other phones is
            // not made then: at most once, see `mirror`.)
            let decision = authority
            decision?.begin()
            defer { decision?.end() }
            guard started, mine == epoch, usable(), var link = machine else {
                recoverSoon = true
                continue
            }
            // An independent phone's already accepted carrier still
            // belongs to the chat even if its sender left meanwhile.
            if audience?.delegated.contains(item.device.hex) == true, !admitted(item, epoch: mine) { continue }
            let effects = link.carrierOutcome(item, saved.outcome, now: clock.now())
            machine = link
            run(effects)
            if saved.first, let audience { mirror(text, typedOn: item.device, for: audience) }
        }
    }

    /// The copy of a text a phone typed, for the assistant's other phones
    /// (plan §5.2: each shows the question next to the answer). Made once,
    /// at the text's first acceptance, for the phones that were paired
    /// when the text was handed to the assistant, each under the same rule
    /// as every kept text: not after a wipe that was taken since, and not
    /// for a phone that is no longer paired as it was. It goes behind what
    /// is already kept (a copy never overtakes a kept reply) and is written
    /// at once when nothing is.
    ///
    /// At most once: when the link was recovered while the text was inside
    /// the assistant, or the process ends between the acceptance and this
    /// call, the other phones do not get the copy (the sender's resend
    /// finds the text stored and is not a first acceptance). The text is
    /// in the assistant's history either way.
    private func mirror(_ text: String, typedOn sender: LinkPublicKey, for audience: Scope) {
        let others = audience.audience.keys.filter { !LinkText.same($0, sender.hex) }.sorted()
        guard !others.isEmpty else { return }
        for hex in others {
            guard let key = try? LinkPublicKey(hex: hex) else { continue }
            if held.count >= Self.maximumHeldSends {
                held.removeFirst()
                lostSends += 1
            }
            held.append(Kept(text: text, role: .user, only: key, scope: audience, typedOn: sender))
            mirrored += 1
        }
        flush()
    }

    /// What fetching a phone's file came to.
    enum Fetched: Equatable {
        case plain([UInt8])
        /// Refused for good, with the code the phone is told.
        case refused(String)
        /// Not now (no host answered): the phone sends it again.
        case notNow
    }

    /// The file's bytes: from the item itself (the relay fallback), or from
    /// its URL, then each fallback URL, in order. A URL that is not one the
    /// computer fetches (`BlobEndpoint`), a 404 and bytes that do not hash
    /// to `x` move on to the next; a size over the cap ends it at once.
    /// Nothing is decrypted before its hash is checked.
    func fetch(_ description: DirectMessage.FileDescription, inline: String?, permission: PhonePermission? = nil) async -> Fetched {
        var client = blobClient
        client.permission = permission
        let cap = BlossomClient.maximumStoredBytes
        if let size = description.encryptedSize, size > Int64(cap) { return .refused("too_large") }
        if let inline {
            guard let stored = BlobCipher.fromBase64(inline), stored.count <= BlossomClient.maximumInlineBytes else {
                return .refused("file_unavailable")
            }
            guard let plain = try? BlobCipher.decrypt(stored, description: description) else { return .refused("file_unavailable") }
            return .plain(plain)
        }
        var transient = false
        var refusedAddresses = 0
        let urls = [description.url] + description.fallbackURLs
        for url in urls {
            switch await client.download(url, maximumBytes: cap) {
            case .bytes(let stored):
                if let plain = try? BlobCipher.decrypt(stored, description: description) { return .plain(plain) }
            case .gone:
                continue
            case .refusedAddress:
                refusedAddresses += 1
            case .tooLarge:
                return .refused("too_large")
            case .unavailable:
                transient = true
            }
        }
        if transient { return .notNow }
        return .refused(refusedAddresses == urls.count ? "file_address" : "file_unavailable")
    }

    /// A phone's file: fetched, then handed to the assistant, whose saved
    /// carrier settles the item. While it is fetched the item's receipt is
    /// admitted with a live handler (a resend is "in progress"); a file
    /// that cannot be fetched now settles nothing (`not_saved`, the phone
    /// sends it again).
    private func takeFile(
        _ item: LinkInboundItem, _ description: DirectMessage.FileDescription, inline: String?, attachedTo: String?,
        carriers: PhoneLinkCarriers, epoch mine: Int
    ) async {
        guard let carrierID = item.carrierID else { return }
        // Who a copy of the file goes to if the assistant takes it (plan
        // §5.2): the phones that are paired now, as it is handed over,
        // before the fetch (a phone paired while the file was fetched or
        // inside the assistant gets nothing from before its pairing).
        let audience = machine.map { scope($0) }
        guard admitted(item, epoch: mine, claim: true) else { return }
        let fetched = await fetch(description, inline: inline, permission: permission(for: item.device))
        var notice: String?
        var first = false
        let outcome: CarrierOutcome
        switch fetched {
        case .refused(let code):
            filesRefused += 1
            outcome = .saved(.refused(code: code))
        case .notNow:
            filesNotFetched += 1
            outcome = .notSaved
        case .plain(let bytes):
            guard admitted(item, epoch: mine) else {
                handing = false
                recoverSoon = true
                return
            }
            let taken = await carriers.savePhoneFile(PhoneInboundFile(
                carrierID: carrierID, itemID: item.itemID, device: item.device.hex, bytes: bytes,
                mimeType: description.mimeType, name: item.fileName, fileClass: item.fileClass, attachedTo: attachedTo))
            if case .saved(.refused) = taken.outcome { filesRefused += 1 } else if case .saved = taken.outcome { filesTaken += 1 }
            outcome = taken.outcome
            notice = taken.notice
            first = taken.first
        }
        handing = false
        let decision = authority
        decision?.begin()
        defer { decision?.end() }
        guard started, mine == epoch, usable(), var link = machine else {
            recoverSoon = true
            return
        }
        guard admitted(item, epoch: mine) else { return }
        let effects = link.carrierOutcome(item, outcome, now: clock.now())
        machine = link
        run(effects)
        if let notice { try? deliver(notice, role: .notice, only: item.device) }
        if first, let audience, case .plain(let bytes) = fetched {
            startMirror(bytes, mimeType: description.mimeType, from: item, for: audience, epoch: mine)
        }
    }

    /// (R3.) The copy is made by a task of its own: the receiving queue goes
    /// on at once (the text of a photo is taken while the photo's copy is
    /// still uploading, so the other phones may see the text's copy first).
    /// Who it is for, and that it is the file's first acceptance, were
    /// fixed above; the epoch and the wipe generation are looked at again
    /// after the upload, and a kept text is never overtaken (the copy is
    /// dropped and counted instead).
    private func startMirror(_ bytes: [UInt8], mimeType: String, from item: LinkInboundItem, for audience: Scope, epoch mine: Int) {
        mirrorSerial += 1
        let serial = mirrorSerial
        mirrors[serial] = Task { [weak self] in
            await self?.mirrorFile(bytes, mimeType: mimeType, from: item, for: audience, epoch: mine)
            self?.mirrors[serial] = nil
        }
    }

    /// Ends every copy being made (`stop`, a wipe). A copy cancelled in its
    /// upload posts nothing; its record stays for the tick.
    private func endMirrors() {
        for task in mirrors.values { task.cancel() }
    }

    /// Selftests: the copies being made, and a wait for them.
    var mirrorsInFlightForTesting: Int { mirrors.count }
    func awaitMirrorsForTesting() async {
        while let next = mirrors.values.first { await next.value }
    }

    /// The copy of a file a phone sent, for the assistant's other phones
    /// (plan §5.2, as `mirror` is for a text): made once, at the file's
    /// first acceptance, for the phones that were paired when the file was
    /// handed over, under the rule of every kept text: not after a wipe
    /// taken since, not for a phone that is no longer paired as it was,
    /// and never back to the phone it came from.
    ///
    /// The computer sends its own copy, as it sends any file (a fresh key,
    /// its own uploads and record in `phone-blobs.json`, or the relays for
    /// a small file no host takes), as ONE entry for exactly those phones
    /// (`.devices`), marked `user` and with the sender's short id. So the
    /// copy's uploads are deleted once every phone it is for acknowledged
    /// it or was removed (or a wipe or reset emptied the outgoing log), and
    /// the 72-hour sweep and the upload again count those phones like any
    /// file the assistant sent. It never overtakes a kept text: when one
    /// stays kept, the copy is not made.
    ///
    /// At most once, and best effort: a copy that cannot be made (no host
    /// and too large for the relays, the record file or the link's files
    /// not known, the link recovered meanwhile, the process ending) is
    /// counted and not tried again. The file is in the assistant's history
    /// either way; a resend of it is not a first acceptance.
    private func mirrorFile(
        _ bytes: [UInt8], mimeType: String, from item: LinkInboundItem, for audience: Scope, epoch mine: Int
    ) async {
        let sender = item.device
        func meant(_ link: AssistantLink) -> [LinkPublicKey] { audience.still(in: link, except: sender) }
        guard admitted(item, epoch: mine), let before = machine, before.wipeGeneration == audience.wipe, !meant(before).isEmpty else { return }
        guard let hosts = blobHosts, let sealed = try? BlobCipher.seal(bytes, entropy: &entropy) else {
            fileMirrorsLost += 1
            return
        }
        let mid = LinkHex.encode(entropy.nextBytes(8))
        var client = blobClient
        client.permission = uploadPermission(meant(before), sender: sender)
        let sent = await blobs.send(sealed, mid: mid, hosts: hosts, client: client, now: { self.clock.now().milliseconds })
        let body: LinkEnvelope.Body
        switch sent {
        case .failure:
            // (A record that was written stays for the tick, which deletes
            // what reached a host: no entry holds it.)
            fileMirrorsLost += 1
            return
        case .success(.uploaded(let urls)):
            body = .file(BlobCipher.description(of: sealed, url: urls[0], fallbackURLs: Array(urls.dropFirst()), mimeType: mimeType))
        case .success(.inline):
            body = .inlineFile(BlobCipher.description(of: sealed, url: DirectMessage.inlineURL, mimeType: mimeType), BlobCipher.base64(sealed.stored))
        }
        // The link may have changed while the copy was uploaded (or the
        // copy was ended).
        await waitUntilChecked()
        let decision = authority
        decision?.begin()
        defer { decision?.end() }
        guard admitted(item, epoch: mine), !Task.isCancelled else {
            fileMirrorsLost += 1
            return
        }
        guard !hasKept || flush(), usable(), var current = machine else {
            fileMirrorsLost += 1
            return
        }
        let recipients = meant(current)
        guard current.wipeGeneration == audience.wipe, !recipients.isEmpty else {
            outdatedSends += 1
            return
        }
        let failuresBefore = disk.failedSaves
        do {
            let effects = try current.post(
                body, role: .user, typedOn: sender, to: .devices(recipients), now: clock.now(), entropy: &entropy, messageID: mid,
                fileName: item.fileName, fileClass: item.fileClass)
            machine = current
            run(effects)
            filesMirrored += 1
        } catch {
            machine = current
            if disk.failedSaves != failuresBefore { recoverSoon = true }
            fileMirrorsLost += 1
        }
    }

    var fileMirrorCountsForTesting: (mirrored: Int, lost: Int) { (filesMirrored, fileMirrorsLost) }

    /// Stage S10: deletes what no phone owes any more, sweeps old uploads,
    /// uploads again what a present phone still owes, and lets the files
    /// that waited too long for their text go on alone. Never two at once.
    private func upkeepFiles() {
        guard blobUpkeep == nil, started, usable(), let link = machine else { return }
        // The phones present as the pass starts (as before): a file is
        // uploaded again after the sweep only for one of them that owes it.
        let present = link.devices.filter { isConnected($0.key) }.map(\.key.hex)
        let client = blobClient
        let mine = epoch
        blobUpkeep = Task { [weak self] in
            guard let self else { return }
            defer { self.blobUpkeep = nil }
            @MainActor func recipients(_ mid: String) -> [LinkPublicKey] {
                guard self.started, self.epoch == mine, self.usable(), let current = self.machine else { return [] }
                let active = Set(current.devices.map { $0.key.hex })
                return current.owers(of: mid)?.filter { present.contains($0.hex) && active.contains($0.hex) } ?? []
            }
            await self.blobs.tick(
                owes: { mid in
                    guard self.started, self.epoch == mine, self.usable(), let current = self.machine else { return nil }
                    return self.deciding {
                        guard current.delegatedAssociations.count == current.devices.filter({ $0.association != nil }).count
                        else { return nil }
                        return current.owes(messageID: mid)
                    }
                }, presentOwer: { !recipients($0).isEmpty }, client: client,
                permission: { self.uploadPermission(recipients($0)) }, now: { self.clock.now().milliseconds })
            guard self.started, self.epoch == mine, self.usable() else { return }
            if self.membership != nil, let manager = self.carriers as? ConversationManager {
                await self.releaseExtraMedia(manager, epoch: mine)
            } else {
                await self.carriers?.phoneFilesTick()
            }
        }
    }

    /// The ordinary carrier tick admits a batch. An extra needs a fresh
    /// decision for each expired attachment, including after a prior
    /// acceptance suspended. Leave blocked files alone without stalling
    /// another phone. Only remove the exact entry that was accepted.
    private func releaseExtraMedia(_ manager: ConversationManager, epoch mine: Int) async {
        guard let list = manager.readPhoneMedia() else { return }
        for entry in list {
            guard started, epoch == mine, usable(), !manager.admissionPaused,
                  !manager.isRestoringMind, manager.phoneIntakeIsOpen else { return }
            guard Date().timeIntervalSince1970 - entry.at >= ConversationManager.phoneMediaWindowSeconds,
                  let id = UUID(uuidString: entry.carrier), !manager.phoneMediaClaimed.contains(entry.carrier),
                  manager.readPhoneMedia()?.contains(entry) == true else { continue }
            let names = (entry.images + entry.documents).map(\.name)
            let stored = Set((manager.messages + manager.pendingMidTurnMessages).flatMap {
                $0.imageFileNames + $0.documentFileNames
            })
            if names.isEmpty || !names.allSatisfy(stored.contains) {
                let claimed = deciding {
                    guard machine?.devices.contains(where: { $0.key.hex == entry.device }) == true else { return false }
                    return manager.phoneMediaClaimed.insert(entry.carrier).inserted
                }
                guard claimed else { continue }
                let message = Message(id: id, role: .user, content: "", timestamp: manager.phoneCarrierStamp(),
                                      imageFileNames: entry.images.map(\.name), documentFileNames: entry.documents.map(\.name),
                                      imageFileSizes: entry.images.map(\.size), documentFileSizes: entry.documents.map(\.size),
                                      originChannel: Self.address)
                let accepted = await manager.acceptPhoneMessage(message)
                manager.phoneMediaClaimed.remove(entry.carrier)
                guard case .saved = accepted.outcome else { continue }
            }
            guard started, epoch == mine, usable(), let remaining = manager.readPhoneMedia(),
                  remaining.contains(entry) else { continue }
            _ = manager.writePhoneMedia(remaining.filter { $0 != entry })
        }
    }

    var assistantKeyHexForTesting: String? { secret?.publicKey.hex }
    /// (0.2.80) This assistant's public key (a public value): part of each
    /// phone's pairing id.
    var assistantPublicKeyHex: String? { secret?.publicKey.hex }

    // Select the discovery path only. Neither path can admit a caller on this alone.
    var isProduction: Bool { configuration.production }

    // Structural only. No Link decision or retained permission under the
    // writer's locks. This never supplies a directory or enrollment identity.
    func extraPickerIdentity(for manager: ConversationManager) throws -> LinkPublicKey {
        guard configuration.production, AssistantProfile.isExtra, publisher == nil,
              let membership, membership.profile == AssistantProfile.selectedName,
              membership.config == StoragePaths.configRoot, membership.root == StoragePaths.dataRoot,
              disk.directory.path.utf8.elementsEqual(membership.root.path.utf8),
              manager.appFolder.path.utf8.elementsEqual(disk.directory.path.utf8),
              manager.phoneDiscovery.active == nil, carriers === manager, manager.phoneLink === self,
              (manager.channels[.phone] as? PhoneLinkService) === self,
              started, !recoverSoon, grantTransition == nil, pause == nil, filesKnown, hasReceipts,
              let key = secret?.publicKey, machine?.assistant == key, authority?.key == key
        else { throw PhonePrivateFile.Unknown() }
        return key
    }

    /// A cached no-key, stopped or recovering service cannot vouch for a
    /// new identity. Never revive it as a side effect of local management.
    func mainIdentity(for manager: ConversationManager) throws -> LinkPublicKey {
        guard configuration.production else { throw PhonePrivateFile.Unknown() }
        return try attachedMainIdentity(manager)
    }

    /// Only the isolated dispatch exercise can opt in here.
    func pickerLabOwner(_ manager: ConversationManager) -> Bool {
        guard !configuration.production, adaCLIVersion.hasSuffix("-dev"),
              let writer = manager.settingsWriterStorage, carriers === manager,
              membership == nil, publisher != nil else { return false }
        return PhoneChannelSelftest.pickerDispatchEnabled(manager, self, writer)
    }

    // Structural owner only. The caller must also hold the exact inquiry
    // or numbered registration. Safe inside the writer's locked handoff.
    func mainPickerIdentity(for manager: ConversationManager) throws -> LinkPublicKey {
        guard configuration.production, AssistantProfile.isDefault, MemberEntry.generation == nil,
              manager.phoneLink === self, (manager.channels[.phone] as? PhoneLinkService) === self,
              manager.appFolder.path.utf8.elementsEqual(disk.directory.path.utf8),
              let writer = manager.settingsWriterStorage, writer.host === manager,
              SettingsClient.inProcessWriter === writer, LiveEnrollment.owns(manager)
        else { throw PhonePrivateFile.Unknown() }
        if let member = MemberEntry.current {
            guard !member.sidecar.coordinator, manager.upgradeMonitorTask?.isCancelled == false
            else { throw PhonePrivateFile.Unknown() }
        } else if manager.upgradeMonitorTask != nil || CoordinationMode.active { throw PhonePrivateFile.Unknown() }
        return try discoveryIdentity(for: manager)
    }

    /// Picker reads never use the dispatch lab's directory identity. Check
    /// the original Link registration again outside the membership locks.
    func pickerReadIdentity(for manager: ConversationManager, inquiry: PhoneInquiry,
                            context: PhoneRequestContext) throws -> LinkPublicKey {
        guard configuration.production, inquiry.association == nil,
              registeredInquiry(inquiry.message, context: context, carriers: manager) === inquiry
        else { throw PhonePrivateFile.Unknown() }
        return try mainPickerIdentity(for: manager)
    }

    private func attachedMainIdentity(_ manager: ConversationManager) throws -> LinkPublicKey {
        guard publisher != nil, membership == nil, carriers === manager,
              disk.directory.path == StoragePaths.dataRoot.path, started, !recoverSoon,
              grantTransition == nil, pause == nil, filesKnown, let secret else { throw PhonePrivateFile.Unknown() }
        return secret.publicKey
    }

    func discoveryIdentity(for manager: ConversationManager) throws -> LinkPublicKey {
        guard let publisher, publisher.root.path.utf8.elementsEqual(MachinePaths.defaultDataRoot().path.utf8),
              publisher.registry.path.utf8.elementsEqual(MachinePaths.sharedRoot().path.utf8),
              publisher.storeLock == PhoneMainMembership.live.storeLock else { throw PhonePrivateFile.Unknown() }
        if configuration.production { return try mainIdentity(for: manager) }
        guard adaCLIVersion.hasSuffix("-dev"), PhoneChannelSelftest.discoveryService === self || pickerLabOwner(manager)
        else { throw PhonePrivateFile.Unknown() }
        return try attachedMainIdentity(manager)
    }

    var usesFixtureCarriers: Bool {
        adaCLIVersion.hasSuffix("-dev") && !configuration.production && carriers != nil && !(carriers is ConversationManager)
    }

    func enrollmentPin(_ request: PhoneOperationRequest, carriers owner: ConversationManager,
                       submission: PhoneRequestValidity) -> PhoneOperationActivation.Enrollment? {
        guard configuration.production, registeredEnrollment(request, carriers: owner) === submission else { return nil }
        return liveRequests.first { $0.validity === request.context.validity }?.mainEnrollment?.pin
    }

    /// Enrollment has a separate, numbered callback. A new context with
    /// identical fields cannot borrow this submission or substitute its item.
    func registeredEnrollment(_ request: PhoneOperationRequest, carriers owner: ConversationManager) -> PhoneRequestValidity? {
        let context = request.context
        guard !Task.isCancelled, request.service === self, carriers === owner, request.association == nil,
              request.assistant == request.operation.computer, let lifetime = context.enrollment,
              let entry = liveRequests.first(where: { $0.validity === context.validity }),
              let (receipt, original) = entry.submission, receipt == request.item, lifetime === original,
              let operation = entry.enrollment,
              PhoneEnrollmentSession.sameSubmission(request.operation, original: operation, context: context,
                  validity: entry.validity, id: entry.id, device: entry.device, pairing: entry.pairing, wipe: receipt.generation)
        else { return nil }
        guard lifetime.isValid, upgradeWorkBusy, inquiryAdmitted,
              enrollmentTransport(operation, context: context) != nil, let link = machine,
              link.assistant == request.assistant,
              deciding({
                  link.isAuthorized(context.device, pairing: entry.pairing) && link.devices.contains {
                      $0.key == context.device && $0.pairingGeneration == entry.pairing &&
                          $0.association == nil && $0.wipeAcknowledged == context.wipeGeneration
                  }
              }), lifetime.isValid else {
            lifetime.revoke()
            return nil
        }
        return lifetime
    }

    /// (0.2.80) The folder of the link's files (and of the reset epoch and
    /// the confirmation record beside them).
    var dataDirectory: URL { disk.directory }

    /// (0.2.80) What `reset()` would refuse before it changes anything, so
    /// a caller can ask before writing the reset epoch.
    func resetRefusal() -> PhoneLinkRefusal? {
        guard grantTransition == nil else { return .busy }
        guard started else { return .stopped }
        guard !draining, waiting.isEmpty else { return .busy }
        return nil
    }

    /// (0.2.80, C.0) `device` newly completed a session (its `sync`
    /// consumed the current challenge) through a relay of the saved list.
    /// It is evidence only when the relay configuration (the saved list's
    /// digest, the relay state's version and identity) is the one the
    /// challenge was first issued under, and the saved outbox is read and
    /// owes that phone no relay announcement (one could still move it to
    /// another list). The guarantee: a fresh session through a saved relay
    /// with no announcement left to move the phone away; not that it
    /// adopted any particular announcement. Never for a pairing whose
    /// incoming numbering lost its continuity in the current wipe
    /// generation (recorded, or known to this process). Recorded in
    /// `phone-link-confirmed.json` unless already there, kept to the phones
    /// paired now, from the record as read (one that cannot be read is not
    /// replaced). Written with the phased writer, never the link's own
    /// storage (a failure here is not one of the link's failed saves): not
    /// replaced, the record stays and the next session tries again. No
    /// evidence while the reset epoch or the relay state cannot be read.
    private func confirm(_ device: LinkDevice) {
        guard let secret, let link = machine, let config = relayConfiguration(assigning: false),
              sessionConfig[device.key.hex]?.config == config else { return }
        // No relay announcement owed to it: established, not assumed (an
        // outbox that cannot be read or read through records nothing).
        switch disk.read(LinkFile.outbox.rawValue) {
        case .absent: break
        case .unreadable: return
        case .value(let outbox):
            guard let owed = PhoneLinkRecovery.owedRelayAnnouncements(outbox: outbox, devices: link.devices),
                  !owed.contains(device.key.hex.lowercased()) else { return }
        }
        let epoch = PhoneLinkEpoch.read(directory: disk.directory)
        guard epoch != PhoneLinkEpoch.unreadableMarker else { return }
        let assistant = secret.publicKey.hex
        func id(_ d: LinkDevice) -> String {
            ConversationManager.pairingID(assistant: assistant, phone: d.key, generation: d.pairingGeneration, pairedAt: d.pairedAt, resetEpoch: epoch)
        }
        let entry = PhoneLinkConfirmations.Entry(id: id(device), relays: config.digest, version: config.version, state: config.identity)
        // A loss is the device pairing's, whatever key or epoch it was found under.
        let deviceKey = PhoneLinkConfirmations.deviceID(device)
        guard !PhoneLinkLosses.lost(directory: disk.directory, wipe: link.wipeGeneration).contains(deviceKey) else { return }
        let current = Set(link.devices.map(id))
        let currentDevices = Set(link.devices.map(PhoneLinkConfirmations.deviceID))
        guard current.contains(entry.id) else { return }
        // Check persisted losses as well before repairing anything.
        // Never replace a record that cannot be read.
        var record = PhoneLinkConfirmations.Record()
        switch PhoneLinkConfirmations.read(directory: disk.directory) {
        case .absent: break
        case .notKnown: return
        case .value(let stored):
            if stored.lost.contains(where: { $0.device == deviceKey && $0.wipe == link.wipeGeneration }) { return }
            record = stored
        }
        // The guard reads the file again, even while we still have the
        // challenge's state in memory. Repair a missing identity before
        // returning for existing evidence. Leave unreadable, unsupported
        // and differently identified documents alone.
        switch PhoneLinkConfirmations.relayStateReading(directory: disk.directory) {
        case .unusable: return
        case .usable(nil, _):
            guard let state = delivery.relayState, delivery.saveRelayState(state) else { return }
        case .usable(let identity?, let version):
            guard identity == config.identity, version == config.version else { return }
        }
        if record.entries.contains(entry) { return }
        record.entries.removeAll { !current.contains($0.id) || $0.id == entry.id }
        // A loss matters in its own wipe generation only.
        record.lost.removeAll { !currentDevices.contains($0.device) || $0.wipe != link.wipeGeneration }
        record.entries.append(entry)
        if PhoneLinkConfirmations.write(record, directory: disk.directory) == .notWritten { confirmationWriteFailures += 1 }
    }

    /// (0.2.80, C.0) Recovery found the paired phones without their
    /// receipts document: it loads an empty one and writes it, and their
    /// incoming numbering has lost its continuity (a phone's next numbered
    /// message would wait for one it no longer has). Recorded before that
    /// empty document replaces the evidence of the loss, with the wipe
    /// generation (a wipe restarts the numbering); their evidence goes.
    /// Known to this process from now on whatever the write does. True
    /// once the record reads with the losses; false when it could not be
    /// written (the caller leaves the receipts document absent).
    private func noteLostContinuity(_ link: AssistantLink, key: LinkSecretKey) -> Bool {
        // Their evidence under the key read now goes too (evidence under
        // another key never counts against a recorded loss either).
        let epoch = PhoneLinkEpoch.read(directory: disk.directory)
        let ids = Set(link.devices.map {
            ConversationManager.pairingID(assistant: key.publicKey.hex, phone: $0.key, generation: $0.pairingGeneration, pairedAt: $0.pairedAt, resetEpoch: epoch)
        })
        let recorded = Self.recordLostContinuity(link.devices, wipe: link.wipeGeneration, removingEvidence: ids, directory: disk.directory)
        if !recorded { confirmationWriteFailures += 1 }
        return recorded
    }

    /// (0.2.80, C.0) The continuity loss of `devices` in wipe generation
    /// `wipe`, by device pairing (whatever key or reset epoch they are read
    /// under: a restore can briefly carry another key), known to this
    /// process from now on and written to the record. True once the record
    /// reads with the losses. Also the file-only wipe's, best effort.
    static func recordLostContinuity(_ devices: [LinkDevice], wipe: Int64, removingEvidence ids: Set<String>, directory: URL) -> Bool {
        let lost = devices.map(PhoneLinkConfirmations.deviceID)
        PhoneLinkLosses.note(lost, wipe: wipe, directory: directory)
        // Every pairing listed now is among them, so a record that cannot
        // be read is replaced by one holding these losses alone: nothing
        // that still matters is dropped.
        var record = PhoneLinkConfirmations.Record()
        if case .value(let stored) = PhoneLinkConfirmations.read(directory: directory) { record = stored }
        record.entries.removeAll { ids.contains($0.id) }
        record.lost.removeAll { $0.wipe != wipe }
        for device in lost where !record.lost.contains(where: { $0.device == device && $0.wipe == wipe }) {
            record.lost.append(PhoneLinkConfirmations.Lost(device: device, wipe: wipe))
        }
        switch PhoneLinkConfirmations.write(record, directory: directory) {
        case .written:
            return true
        case .notDurable:
            guard case .value(let readBack) = PhoneLinkConfirmations.read(directory: directory) else { return false }
            return lost.allSatisfy { device in readBack.lost.contains { $0.device == device && $0.wipe == wipe } }
        case .notWritten:
            return false
        }
    }

    struct RelayConfiguration: Equatable { var digest: String; var version: Int64; var identity: String }

    /// The saved list's digest and the relay state's version and identity
    /// now; nil when one cannot be read. `assigning`: give the relay state
    /// its identity if it has none (written first; nil if that fails).
    private func relayConfiguration(assigning: Bool) -> RelayConfiguration? {
        guard let saved = relayAddresses(), var state = delivery.relayState else { return nil }
        // An identity the confirmation record would refuse is no identity:
        // replaced when assigning, never written into the record.
        if let existing = state.id, !ConversationManager.validPairingID(existing) { state.id = nil }
        if state.id == nil {
            guard assigning else { return nil }
            var generator = SystemRandomNumberGenerator()
            state.id = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
            guard delivery.saveRelayState(state) else { return nil }
        }
        guard let identity = state.id else { return nil }
        return RelayConfiguration(digest: PhoneLinkConfirmations.relayDigest(saved, canonical: canonicalRelay), version: state.version, identity: identity)
    }

    /// (0.2.80) Whether this service's saved relay addresses hold one its
    /// own endpoint conversion accepts (nil: the file cannot be read): the
    /// transport a remaining phone needs to count as a way.
    func savedRelayUsable() -> Bool? {
        ReachRule.savedRelayUsable(disk.loadRelays(), accepts: { configuration.endpoint($0) != nil })
    }

    /// Whether the relay a wrap came through (its index in the set) is one
    /// of the saved list, not only an address kept for told phones.
    private func throughSavedRelay(_ index: Int) -> Bool {
        guard index >= 0, index < dialledEndpoints.count, let saved = relayAddresses() else { return false }
        return saved.contains { canonicalRelay($0) == dialledEndpoints[index] }
    }

    /// The control message an effect transmits to `device`, if it does.
    nonisolated static func control(_ effect: AssistantEffect, to device: LinkPublicKey) -> ControlMessage? {
        guard case .transmit(let transmission) = effect, LinkText.same(transmission.recipient.hex, device.hex),
              transmission.rumor.kind == LinkEnvelope.controlKind,
              let envelope = try? LinkEnvelope(rumor: transmission.rumor, recipient: transmission.recipient),
              case .control(let message) = envelope.body else { return nil }
        return message
    }

    /// Whether `effects` (one received message's) newly complete a session
    /// with `device`: the link answers with its own `sync` and counts no
    /// `staleReconcile`. (The link's other answering case, a repeat of the
    /// `sync` that already reconciled the session, counts `staleReconcile`.)
    nonisolated static func newlyCompletesSession(_ effects: [AssistantEffect], with device: LinkPublicKey) -> Bool {
        let stale = effects.contains { if case .counted(.staleReconcile) = $0 { return true }; return false }
        return !stale && effects.contains { control($0, to: device)?.type == .reconcile }
    }

    /// The session challenge `effects` issue to `device`, if they do: the
    /// link's `hello` answer (it carries `echo`), whose `n` is the challenge.
    /// A repeated `hello` can get the same challenge again.
    nonisolated static func challenge(_ effects: [AssistantEffect], to device: LinkPublicKey) -> String? {
        for effect in effects {
            if let message = control(effect, to: device), message.type == .hello, message.text("echo") != nil { return message.text("n") }
        }
        return nil
    }

    var confirmationWriteFailuresForTesting: Int { confirmationWriteFailures }
    var failedLinkSavesForTesting: Int { disk.failedSaves }

    var fileCountsForTesting: (taken: Int, refused: Int, notFetched: Int, sent: Int, inline: Int) {
        (filesTaken, filesRefused, filesNotFetched, filesSent, filesInline)
    }

    /// Selftests: one upkeep pass, awaited.
    func upkeepFilesForTesting() async {
        if let running = blobUpkeep { await running.value }
        upkeepFiles()
        if let running = blobUpkeep { await running.value }
    }

    /// A sign-in address typed as text: an effect, recorded as begun in
    /// the receipts before it runs, never a message and never run twice.
    private func takeSignIn(_ item: LinkInboundItem, _ text: String, carriers: PhoneLinkCarriers, epoch mine: Int) async {
        let begun = deciding {
            guard admitted(item, epoch: mine), var link = machine else { return false }
            do {
                try link.beginEffect(item)
                machine = link
                return admitted(item, epoch: mine, claim: true)
            } catch {
                machine = link
                suspendIfUnknown()
                return false
            }
        }
        guard begun else { return }
        let reply = await carriers.takePhoneSignIn(text)
        handing = false
        // The effect ran. If the link it belonged to is gone, its receipts
        // are found as begun by the recovery and settled `uncertain`; it
        // is not run again.
        let decision = authority
        decision?.begin()
        defer { decision?.end() }
        guard started, mine == epoch, usable(), var after = machine else {
            recoverSoon = true
            return
        }
        guard admitted(item, epoch: mine) else { return }
        let effects = after.finishEffect(item, outcome: .signIn, now: clock.now(), entropy: &entropy)
        machine = after
        run(effects)
        if let reply { try? deliver(reply, role: .notice, only: item.device) }
    }
}

// MARK: - Private owner enrollment

extension PhoneLinkService {
    /// A newly created owner with confirmed empty phone storage. No ordinary
    /// code is issued. Loading and first recovery run with the key install.
    func startForEnrollment() {
        started = true
        epoch += 1
        pause = .noKey
        startTicker()
    }

    private var enrollmentAdmitted: Bool {
        started && !recoverSoon && carriers?.phonePairingIsAdmitted == true && carriers?.phoneIntakeIsOpen == true
            && (!configuration.production || PhoneExperiment.isEnabled())
    }

    /// Another grant, or the recovery after one that failed.
    private var grantIsOnlyLater: Bool { enrollmentAdmitted && (grantTransition != nil || pause == .failedSave) }

    /// A phone's message was saved after `extra` looked at this link: only
    /// that look is out of date, nothing was refused.
    func hasMoved(since extra: PhoneEnrollmentExtra) -> Bool {
        started && secret?.publicKey == extra.running && authority?.pairings != extra.observedPairings
    }

    func grantReached(_ moment: GrantMoment) async { await grantStepForTesting?(moment) }

    func enrollmentExtra(name: String, defaults: [String]) throws -> PhoneEnrollmentExtra {
        guard enrollmentAdmitted, grantTransition == nil, let membership, publisher == nil,
              (pause == .noKey && machine == nil && secret == nil) ||
                (pause == nil && filesKnown && secret != nil && delivery.relayState != nil)
        else {
            throw PhonePrivateFile.Unknown(busy: grantIsOnlyLater)
        }
        return PhoneEnrollmentExtra(source: membership, disk: disk, keys: keys, clock: clock,
                                    configuration: configuration, defaults: defaults, name: name,
                                    running: secret?.publicKey, observedPairings: authority?.pairings)
    }

    func issueGrant(_ proposal: PhoneEnrollmentExtra.Proposal, extra: PhoneEnrollmentExtra,
                    evidence: PhoneEnrollmentEvidence, current: @escaping @Sendable () -> Bool) async throws
        -> PhoneEnrollmentExtra.Issued {
        guard enrollmentAdmitted, grantTransition == nil, disk === extra.disk, extra.running == secret?.publicKey,
              pause == .noKey || (pause == nil && filesKnown), !Task.isCancelled
        else { throw PhonePrivateFile.Unknown(busy: grantIsOnlyLater) }
        guard !hasMoved(since: extra) else { throw PhonePrivateFile.Unknown(busy: true) }
        let transition = PhoneRequestValidity()
        grantTransition = transition
        defer { grantTransition = nil }
        let before = machine
        let scope = authority
        let observed = scope?.pairings
        let mine = epoch
        let saves = disk.activity.saves
        var installed = false
        do {
            await grantReached(.prepared)
            let issued = try await Task.detached {
                try extra.issueGrant(proposal, evidence: evidence, previous: before, scope: scope, observed: observed,
                                     current: { transition.isValid && current() })
            }.value
            await grantReached(.saved)
            guard started, epoch == mine, transition.isValid, disk.failedSaves == failuresSeen else {
                throw PhonePrivateFile.Unknown()
            }
            issued.scope.observed(Array(issued.saved))
            authority = issued.scope
            secret = proposal.key
            installed = true
            machine = issued.link
            pause = nil
            openOffer = 0
            if before == nil { recoveries += 1 }
            guard enrollmentAdmitted, !Task.isCancelled else { throw PhonePrivateFile.Unknown() }
            plug(enrollmentRelays: proposal.relays)
            return issued
        } catch {
            // This same link took its next step meanwhile (each second, or
            // with a phone's message), which ends what was prepared on the
            // step before. Nothing was refused, so the caller asks again.
            let overtaken = !installed && started && mine == epoch && transition.isRevoked
            // A save may have replaced a file before reporting failure.
            // Never install a snapshot over a concurrent live step.
            if started, mine == epoch, before == nil || disk.activity.saves != saves {
                pause = .failedSave
                revokeRequests { _, _ in true }
                retire()
            }
            throw PhonePrivateFile.Unknown(busy: overtaken || AssistantChanges.passing(error))
        }
    }

    func canHandOff(_ issued: PhoneEnrollmentExtra.Issued) -> Bool {
        enrollmentAdmitted && pause == nil && filesKnown && authority === issued.scope &&
            secret?.publicKey == issued.offer.assistant && authority?.pairings == issued.saved &&
            set != nil && grantTransition == nil && issued.offer.expiresAt > clock.now().seconds
    }

    /// Only the registered, numbered request with this exact validity
    /// object, signer, session and body can acquire this capability.
    func enrollmentSource(_ operation: AssistantOperation, context: PhoneRequestContext)
        -> (PhoneMainMembership, PhoneRequestValidity, PhoneRequestValidity, PhoneLinkClock)? {
        if configuration.production {
            guard let manager = carriers as? ConversationManager, let active = manager.phoneDiscovery.active,
                  case .mainEnrollment(let pin) = active.purpose, active.service === self,
                  pin.operation == operation, active.installation?.matches(active.lifetime, context) == true,
                  (try? active.check(manager)) != nil else { return nil }
        }
        return enrollmentTransport(operation, context: context)
    }

    // Registration is checked before the writer opens and again within
    // active.check. Only enrollmentSource may supply the coordinator.
    private func enrollmentTransport(_ operation: AssistantOperation, context: PhoneRequestContext)
        -> (PhoneMainMembership, PhoneRequestValidity, PhoneRequestValidity, PhoneLinkClock)? {
        guard let publisher, membership == nil, enrollmentAdmitted, pause == nil, filesKnown,
              secret?.publicKey == operation.computer, let link = machine, link.wipeGeneration == context.wipeGeneration,
              context.pairingGeneration > 0, context.validity.isValid, relaysUp > 0, isConnected(context.device),
              link.devices.contains(where: {
                  $0.key == context.device && $0.pairingGeneration == context.pairingGeneration && $0.association == nil
              }),
              let entry = liveRequests.first(where: { $0.validity === context.validity }),
              entry.enrollment == operation, LinkText.same(entry.id, context.requestID), entry.device == context.device.hex,
              entry.pairing == context.pairingGeneration, let connection = entry.connection, connection.isValid,
              enrollmentConnections[entry.device] === connection, let route = entry.route, route.isValid else { return nil }
        if configuration.production {
            guard let registration = entry.mainEnrollment, let task = registration.task,
                  task == SettingsCommitGate.currentTaskKey(), !Task.isCancelled,
                  let (receipt, lifetime) = entry.submission, context.enrollment === lifetime, lifetime.isValid,
                  receipt.device == entry.device, receipt.generation == context.wipeGeneration, receipt.number > 0,
                  case .enroll(let device) = operation.action, device != context.device,
                  operation.target.key != context.device, !operation.target.isMain,
                  requestWork > 0, requestsInFlight > 0, inquiryAdmitted, link.assistant == operation.computer,
                  authority?.key == link.assistant, link.isAuthorized(context.device, pairing: entry.pairing),
                  link.devices.contains(where: {
                      registration.session.matches($0, context: context, epoch: epoch, connection: connection, route: route)
                  }), lifetime.isValid else { return nil }
        }
        return (publisher, connection, route, clock)
    }

    func handOffEnrollment(_ offer: PairingOffer, result: AssistantOperationResult, operation: AssistantOperation,
                           context: PhoneRequestContext, permission: PhonePermission) async -> Bool {
        // The extra owner has just answered over the socket. Revalidate
        // the original manager and sealed installation before wrapping it.
        let manager = carriers as? ConversationManager
        let active = manager?.phoneDiscovery.active
        if configuration.production, manager == nil { return false }
        if let manager {
            guard let active, active.service === self, case .enrollment(let request, _) = active.origin,
                  request.operation == operation, request.context.validity === context.validity,
                  request.context == context, let installation = active.installation else { return false }
            do {
                try active.check(manager)
                try await PhoneEnrollmentSocket.io { try installation.check() }
                try active.check(manager)
            } catch { return false }
        }
        guard let (_, _, route, _) = enrollmentSource(operation, context: context), let link = machine, let set,
              let request = try? operation.request(id: context.requestID, pairing: context.pairingGeneration),
              let grant = try? AssistantEnrollment.grant(for: request, result: result, offer: offer, now: clock.now()),
              let effects = try? link.unnumbered(grant, to: context.device, now: clock.now()),
              effects.count == 1, case .transmit(let transmission) = effects[0],
              transmission.recipient == context.device, transmission.delivery == .ephemeral else { return false }
        // A timeout can leave work queued on the relay loop.
        let sending = PhoneRequestValidity()
        defer { sending.revoke() }
        let installation = active?.installation
        let lifetime = active?.lifetime
        let guarded = PhonePermission(check: {
            sending.isValid && permission.allows() && installation?.permitsHandoff() != false &&
                lifetime?.isValid != false && sending.isValid
        })
        let sent = await set.transmitGrant(transmission, route: route, permission: guarded)
        if let manager {
            guard self.set === set, let active, (try? active.check(manager)) != nil else { return false }
        }
        return sent
    }
}
