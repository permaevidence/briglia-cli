/// Splitting a long text into parts and putting them together again (plan
/// §4.6). A part is one numbered kind 14 rumor carrying `["part","i/n",group]`.
///
/// The splitter never trusts a formula: JSON escaping, padding and the
/// nested base64 decide what fits, so every candidate piece is built and
/// measured (`LinkMeasure`), and cut again when it comes out too large.
public enum LinkChunks {
    /// One text, in all its parts.
    public static let maximumGroupBytes = 1_000_000
    public static let maximumParts = LinkEnvelope.maximumParts
    /// No single wrap carries this much text, whatever the text is.
    static let pieceCeilingBytes = 48_000

    public enum Failure: Error, Equatable, Sendable {
        /// More than a megabyte, or more parts than a group may have: send
        /// it as a file.
        case tooLong
        /// Not even the smallest piece fits a wrap (cannot happen with the
        /// tags this module builds).
        case unsplittable
    }

    /// The fewest pieces, cut between Unicode scalars, such that each one
    /// `fits`. `fits` must be monotone: if a text fits, so does every
    /// prefix of it. A text that fits whole comes back as one piece.
    static func split(_ text: String, fits: (String) -> Bool) throws -> [String] {
        let bytes = Array(text.utf8)
        guard bytes.count <= maximumGroupBytes else { throw Failure.tooLong }
        if bytes.count <= pieceCeilingBytes, fits(text) { return [text] }
        guard !bytes.isEmpty else { throw Failure.unsplittable }
        // Where a piece may end: before a byte that starts a scalar, or at the end.
        var cuts: [Int] = []
        for index in 1..<bytes.count where bytes[index] & 0xc0 != 0x80 { cuts.append(index) }
        cuts.append(bytes.count)
        func piece(_ start: Int, _ end: Int) -> String { String(decoding: bytes[start..<end], as: UTF8.self) }
        var pieces: [String] = []
        var start = 0
        var firstCut = 0
        while start < bytes.count {
            // The largest cut after `start` whose piece fits.
            var low = firstCut
            var high = firstCut
            while high + 1 < cuts.count, cuts[high + 1] - start <= pieceCeilingBytes { high += 1 }
            guard fits(piece(start, cuts[low])) else { throw Failure.unsplittable }
            while low < high {
                let middle = (low + high + 1) / 2
                if fits(piece(start, cuts[middle])) { low = middle } else { high = middle - 1 }
            }
            pieces.append(piece(start, cuts[low]))
            guard pieces.count <= maximumParts else { throw Failure.tooLong }
            start = cuts[low]
            firstCut = low + 1
        }
        return pieces
    }
}

/// Whether something fits one gift wrap, decided by building one. The size
/// of a wrap does not depend on the keys or on the random bytes (ids, keys
/// and signatures have a fixed length), and not on the clock while its
/// reading has ten digits (until the year 2286), so a throwaway key and a
/// fixed clock measure every recipient's wrap. The number is measured at
/// its widest (sixteen digits).
enum LinkMeasure {
    static let clock: Int64 = 2_000_000_000
    static let widestNumber: Int64 = LinkNumber.maximum

    static func fits(kind: Int, content: String, sharedTags: [[String]]) -> Bool {
        var entropy = ScriptedEntropy(seed: "briglia-link/measure")
        let secret = LinkSecretKey.generate(entropy: &entropy)
        guard let rumor = try? LinkEnvelope.rumor(
            kind: kind, content: content, sharedTags: sharedTags, number: widestNumber, sentAt: LinkTime(seconds: clock),
            from: secret.publicKey, to: secret.publicKey)
        else { return false }
        return (try? GiftWrap.wrap(rumor, author: secret, recipient: secret.publicKey, delivery: .durable, now: clock, entropy: &entropy)) != nil
    }

    /// The pieces of a chat text whose envelope is `envelope` (its `part`
    /// is ignored and measured at its widest).
    static func pieces(of text: String, envelope: LinkEnvelope) throws -> [String] {
        if case .inlineFile(let description, _) = envelope.body {
            // (Stage S10) The tags do not depend on the data: measured with
            // a one-character stand-in, which every piece replaces.
            return try pieces(of: text, envelope: envelope, kind: DirectMessage.fileKind, placeholder: .inlineFile(description, "A"))
        }
        return try pieces(of: text, envelope: envelope, kind: DirectMessage.chatKind, placeholder: .chat(""))
    }

    /// The pieces of a text (a chat text, or an inline file's base64) of
    /// the given kind; `placeholder` is the body whose tags are measured.
    static func pieces(of text: String, envelope: LinkEnvelope, kind: Int, placeholder: LinkEnvelope.Body) throws -> [String] {
        var whole = envelope
        whole.body = placeholder
        whole.part = nil
        var widest = whole
        widest.part = LinkEnvelope.Part(index: LinkChunks.maximumParts, count: LinkChunks.maximumParts, group: envelope.messageID ?? "")
        let wholeTags = try whole.sharedTags()
        let partTags = try widest.sharedTags()
        if text.utf8.count <= LinkChunks.pieceCeilingBytes, fits(kind: kind, content: text, sharedTags: wholeTags) {
            return [text]
        }
        return try LinkChunks.split(text) { fits(kind: kind, content: $0, sharedTags: partTags) }
    }
}

/// Puts the parts of one sender's numbered stream together. Parts of a
/// group carry consecutive numbers, so anything else ends the group: a part
/// out of order, a part of another group, an ordinary item in between, or
/// too many bytes. A group is never completed from memory of an earlier
/// run: its parts are acknowledged only together (plan §4.6, §4.7).
struct ChunkAssembler: Sendable {
    enum Step: Equatable, Sendable {
        /// Kept; the group is not complete.
        case incomplete
        /// The last part: the whole text, and the numbers of its parts.
        case complete(text: String, numbers: [Int64])
        /// This part does not continue the group that was open (or opens
        /// none): the open group, if any, is dropped with it.
        case broken
    }

    private var group: [UInt8] = []
    /// Stage S10: whether the open group is an inline file's.
    private var file = false
    private var count = 0
    private var numbers: [Int64] = []
    private var pieces: [String] = []
    private var bytes = 0

    var isOpen: Bool { !numbers.isEmpty }
    /// The numbers held for the open group.
    var held: [Int64] { numbers }

    mutating func reset() {
        group = []
        file = false
        count = 0
        numbers = []
        pieces = []
        bytes = 0
    }

    /// Whether `part` is the next part of the open group.
    func continues(_ part: LinkEnvelope.Part, number: Int64) -> Bool {
        guard isOpen, group == Array(part.group.utf8), count == part.count, part.index == numbers.count + 1,
              let last = numbers.last else { return false }
        return number == last + 1
    }

    mutating func take(_ part: LinkEnvelope.Part, text: String, number: Int64, file: Bool = false) -> Step {
        if part.index == 1 {
            reset()
            group = Array(part.group.utf8)
            self.file = file
            count = part.count
        } else {
            guard continues(part, number: number), self.file == file else {
                reset()
                return .broken
            }
        }
        bytes += text.utf8.count
        guard bytes <= LinkChunks.maximumGroupBytes else {
            reset()
            return .broken
        }
        numbers.append(number)
        pieces.append(text)
        guard part.index == part.count else { return .incomplete }
        let step = Step.complete(text: pieces.joined(), numbers: numbers)
        reset()
        return step
    }
}
