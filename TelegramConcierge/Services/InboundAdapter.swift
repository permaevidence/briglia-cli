import Foundation

// MARK: - The inbound adapter contract
//
// A transport (Telegram today) turns whatever it received into an
// `InboundItem` and hands it to the transport-neutral core
// (`ConversationManager.acceptInbound`). Everything that belongs to the
// transport stays with it and reaches the core only as an `InboundTransport`
// callback, called at a fixed point of the core. The core never asks which
// channel an item came from: the item states its origin.
//
// What stays in the Telegram adapter (`ConversationManager+TelegramInbound.swift`,
// `interceptSIWCPaste`, and the update loop of `startPolling`): update parsing
// and offsets, the per-update confirmation and the persistence of captionless
// buffered media, the paired-chat/sender gate and the bot filter, callback
// queries, managed-bot messages, forward and reply context, file downloads and
// their failure texts, attachment accumulation and the trigger rule, the
// silent 👀 reaction, and the deletion and no-preview reply of an intercepted
// sign-in address. The pending-media and forward/reply buffers are Telegram's.

/// A user input, normalized by its transport adapter: the content the model
/// will see, the files already stored for it, and an explicit origin.
struct InboundItem {
    typealias File = (fileName: String, fileSize: Int)

    /// The user message this item becomes. Built once, when the item is
    /// created, so its id and timestamp belong to the moment of receipt.
    let message: Message

    /// "Nothing starts before the carrier is saved." Off (Telegram): a failed
    /// save is reported through `InboundTransport.notDurablyAccepted` and the
    /// item is processed anyway, because the transport re-delivers it. On: a
    /// failed save takes the item back out, in memory and on disk, and
    /// nothing starts; the outcome is `.notSaved` when the store's file was
    /// read back without the item and `.saveUncertain` otherwise.
    let requireSavedCarrier: Bool

    /// Where the item came from. Never inferred by the core.
    var origin: ChannelAddress? { message.originChannel }

    init(content: String,
         images: [File] = [],
         documents: [File] = [],
         referencedImages: [File] = [],
         referencedDocuments: [File] = [],
         voice: Bool = false,
         origin: ChannelAddress?,
         requireSavedCarrier: Bool = false) {
        var message = Message(
            role: .user,
            content: content,
            imageFileNames: images.map { $0.fileName },
            documentFileNames: documents.map { $0.fileName },
            imageFileSizes: images.map { $0.fileSize },
            documentFileSizes: documents.map { $0.fileSize },
            referencedImageFileNames: referencedImages.map { $0.fileName },
            referencedDocumentFileNames: referencedDocuments.map { $0.fileName },
            referencedDocumentFileSizes: referencedDocuments.map { $0.fileSize },
            originChannel: origin
        )
        if voice { message.voice = true }
        self.init(message: message, requireSavedCarrier: requireSavedCarrier)
    }

    /// An item for a message its adapter has already built; the origin is
    /// the one the message states.
    init(message: Message, requireSavedCarrier: Bool = false) {
        self.message = message
        self.requireSavedCarrier = requireSavedCarrier
    }
}

/// What a transport does at the fixed points of the core. Every callback is
/// the transport's own business; the core only says when.
struct InboundTransport {
    /// The item is not durably accepted (a write failed, or it was refused):
    /// the transport must not confirm it to its sender's side.
    var notDurablyAccepted: @MainActor () -> Void
    /// The item was put in the durable held queue because history cannot be
    /// read; no turn starts until it loads.
    var heldUntilHistoryLoads: @MainActor (Message) async -> Void
    /// The item was refused because the held-message file cannot be read.
    var refusedHeldQueueUnreadable: @MainActor () async -> Void
    /// The item joined the queue of the running turn.
    var queuedForRunningTurn: @MainActor (Message) -> Void
}

/// Why an item was refused outright.
enum InboundRefusal: Equatable {
    /// The file of earlier held messages cannot be read; nothing may be
    /// written over it and no work may start ahead of it.
    case heldQueueUnreadable
}

/// What became of an inbound item.
enum InboundAcceptance: Equatable {
    /// Appended to history and its turn was started. `saved` is false only
    /// when the item allowed that (`requireSavedCarrier` off).
    case startedTurn(saved: Bool)
    /// Joined the running turn's queue. `saved` as above.
    case queuedForRunningTurn(saved: Bool)
    /// Held in the durable queue until history can be read again.
    case heldUntilHistoryLoads
    /// A needed write failed and the item is verifiably in no store: it is
    /// not in memory, and its store's file was read back without it. Nothing
    /// was started. Sending the same item again is safe.
    case notSaved
    /// A needed write failed and the item's absence from its store's file is
    /// not established: the file still holds it (a write can fail after it
    /// replaced the file), the file cannot be read, or — with the carrier
    /// rule off — it was not checked. The item is not in memory and nothing
    /// was started in this process. The file may still hold it, and what
    /// becomes of that copy depends on what touches the store next: a
    /// rewrite from memory drops it; a restart loads it like any stored
    /// message; and while history is unreadable, the next hold reads the
    /// queue file first and so takes the copy back into the held queue. It
    /// must be reconciled by looking the item up (`InboundItem.message.id`),
    /// never sent again blind.
    case saveUncertain
    /// Only with the carrier rule on, whose items keep their id across
    /// resends: history or the queue already holds this item (it was accepted
    /// before, or a restart loaded a copy whose save had been uncertain).
    /// Nothing was added or started; the stored copy is the item.
    case alreadyStored
    /// Phone polish §1.2: no usable AI provider is set up (setup mode). The
    /// item was saved like any message (`saved` as above) and answered
    /// with the fixed setup reply; nothing was started.
    case answeredInSetupMode(saved: Bool)
    /// Refused; nothing was started or kept.
    case refused(InboundRefusal)
}

/// The result of transcribing an inbound voice note.
enum InboundVoiceResult: Equatable {
    case transcribed(String)
    /// Not transcribed; `notice` is the text the sender must be told.
    case failed(notice: String)
}

/// What became of a pasted sign-in address.
struct SignInPasteOutcome: Equatable {
    /// The fixed reply for the sender.
    let reply: String
    /// True when the paste finished a sign-in that reports its own result;
    /// the reply is then not sent.
    let reportedBySignIn: Bool
}
