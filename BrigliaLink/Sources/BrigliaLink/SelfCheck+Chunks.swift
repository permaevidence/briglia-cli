import Foundation

extension BrigliaLinkSelfCheck {
    /// Splitting and reassembly (plan §4.6).
    static func checkChunks(_ log: CheckLog) {
        chunkSplitting(log)
        chunkAssembly(log)
        chunkJourney(log)
    }

    private static func chunkSplitting(_ log: CheckLog) {
        let envelope = LinkEnvelope(body: .chat(""), sentAt: LinkTime(seconds: 1_800_000_000), messageID: "0011223344556677", role: .assistant)
        let short = try? LinkMeasure.pieces(of: "ciao", envelope: envelope)
        log.check("CK1 a text that fits one wrap is one piece", short == ["ciao"])
        let long = String(repeating: "abcdefghij", count: 6_000)
        let pieces = (try? LinkMeasure.pieces(of: long, envelope: envelope)) ?? []
        log.check("CK2 60,000 letters are split, and the pieces put together are the text", pieces.count >= 2 && sameBytes(pieces.joined(), long))
        // Every piece is measured as it will travel: as a part, at the widest number.
        var widest = envelope
        widest.part = .init(index: 64, count: 64, group: "0011223344556677")
        let tags = (try? widest.sharedTags()) ?? []
        log.check("CK3 every piece fits a wrap when built as a part", !pieces.isEmpty && pieces.allSatisfy { LinkMeasure.fits(kind: 14, content: $0, sharedTags: tags) })
        log.check("CK4 the first piece is as large as fits: one more character does not",
                  pieces.count >= 2 && !LinkMeasure.fits(kind: 14, content: pieces[0] + String(pieces[1].prefix(1)), sharedTags: tags))
        // The limit is on what was built: the same number of bytes that
        // escape badly need more pieces.
        let quotes = String(repeating: "\"", count: 60_000)
        let quotePieces = (try? LinkMeasure.pieces(of: quotes, envelope: envelope)) ?? []
        log.check("CK5 60,000 quotation marks need more pieces than 60,000 letters", quotePieces.count > pieces.count && sameBytes(quotePieces.joined(), quotes))
        let mixed = String(repeating: "è😀\u{0301}𝄞", count: 3_000)
        let mixedPieces = (try? LinkMeasure.pieces(of: mixed, envelope: envelope)) ?? []
        log.check("CK6 a text of multi-byte characters is cut between scalars only and put together unchanged",
                  mixedPieces.count >= 2 && sameBytes(mixedPieces.joined(), mixed)
                      && mixedPieces.allSatisfy { Array(String(decoding: Array($0.utf8), as: UTF8.self).utf8) == Array($0.utf8) && $0.utf8.first.map { $0 & 0xc0 != 0x80 } ?? false })
        log.refused("CK7 a text of more than a megabyte is refused: it is a file", LinkChunks.Failure.tooLong) {
            _ = try LinkMeasure.pieces(of: String(repeating: "x", count: LinkChunks.maximumGroupBytes + 1), envelope: envelope)
        }
        log.refused("CK8 a text that would need more than 64 parts is refused", LinkChunks.Failure.tooLong) {
            _ = try LinkChunks.split(String(repeating: "x", count: 650)) { $0.utf8.count <= 10 }
        }
        log.check("CK9 exactly 64 parts are allowed", (try? LinkChunks.split(String(repeating: "x", count: 640)) { $0.utf8.count <= 10 })?.count == 64)
        log.refused("CK10 a measure nothing fits is reported, not looped on", LinkChunks.Failure.unsplittable) {
            _ = try LinkChunks.split("abc") { _ in false }
        }
        let greedy = try? LinkChunks.split("aaaabbbbccccdd") { $0.utf8.count <= 4 }
        log.check("CK11 the pieces are the fewest: each is as long as the measure allows", greedy == ["aaaa", "bbbb", "cccc", "dd"])
        // A measure that would not notice a broken character: it counts
        // only the characters that survived.
        let scalars = try? LinkChunks.split("ààààà") { piece in piece.unicodeScalars.filter { $0.value != 0xfffd }.count <= 2 }
        log.check("CK12 a cut never falls inside a character's bytes", scalars == ["àà", "àà", "à"])
    }

    private static func chunkAssembly(_ log: CheckLog) {
        func part(_ index: Int, _ count: Int, _ group: String = "g") -> LinkEnvelope.Part { .init(index: index, count: count, group: group) }
        var assembler = ChunkAssembler()
        log.check("CK13 parts in order give the text and their numbers",
                  assembler.take(part(1, 3), text: "a", number: 5) == .incomplete && assembler.take(part(2, 3), text: "b", number: 6) == .incomplete
                      && assembler.take(part(3, 3), text: "c", number: 7) == .complete(text: "abc", numbers: [5, 6, 7]) && !assembler.isOpen)
        log.check("CK14 a part that opens no group is refused", assembler.take(part(2, 3), text: "b", number: 9) == .broken)
        _ = assembler.take(part(1, 3), text: "a", number: 10)
        log.check("CK15 a part that skips one ends the group", assembler.take(part(3, 3), text: "c", number: 11) == .broken && !assembler.isOpen)
        _ = assembler.take(part(1, 3), text: "a", number: 12)
        log.check("CK16 a part whose number does not follow ends the group", assembler.take(part(2, 3), text: "b", number: 14) == .broken)
        _ = assembler.take(part(1, 3), text: "a", number: 15)
        log.check("CK17 a part of another group ends the group", assembler.take(part(2, 3, "h"), text: "b", number: 16) == .broken)
        _ = assembler.take(part(1, 3), text: "a", number: 17)
        log.check("CK18 a part that states another count ends the group", assembler.take(part(2, 4), text: "b", number: 18) == .broken)
        _ = assembler.take(part(1, 2), text: "old", number: 19)
        log.check("CK19 a first part starts over: the unfinished group before it is gone",
                  assembler.take(part(1, 2), text: "x", number: 20) == .incomplete && assembler.held == [20]
                      && assembler.take(part(2, 2), text: "y", number: 21) == .complete(text: "xy", numbers: [20, 21]))
        var heavy = ChunkAssembler()
        let half = String(repeating: "x", count: 600_000)
        _ = heavy.take(part(1, 2), text: half, number: 1)
        log.check("CK20 a group of more than a megabyte is dropped", heavy.take(part(2, 2), text: half, number: 2) == .broken && !heavy.isOpen)
    }

    private static func chunkJourney(_ log: CheckLog) {
        let lab = Lab("chunks")
        let phone = lab.phones[0]
        lab.pair()
        let long = String(repeating: "Una risposta lunga. ", count: 1_600)
        lab.post(long)
        let entries = lab.assistant.machine.device(0).counter
        log.check("CK21 a long reply travels as parts with consecutive numbers and is shown once, whole",
                  entries >= 2 && phone.shown.count == 1 && sameBytes(phone.shown.first?.text, long) && phone.shown.first?.number == entries)
        log.check("CK22 its parts are acknowledged together: the log is empty", lab.assistant.machine.device(0).acknowledged == entries && lab.assistant.machine.outbox.entries.isEmpty)
        let question = String(repeating: "Una domanda lunga? ", count: 1_600)
        lab.say(question)
        log.check("CK23 a long text from the phone arrives as one item, accepted once, with one receipt per part",
                  lab.assistant.texts.count == 1 && sameBytes(lab.assistant.texts.first, question) && (lab.assistant.processed.last?.receipts.count ?? 0) >= 2
                      && phone.machine.unanswered == 0)
        // A part lost on the way: nothing is shown until the resend completes the group.
        var dropped = false
        lab.carries = { end, _ in
            if end == 0, !dropped {
                dropped = true
                return false
            }
            return true
        }
        lab.post(long)
        log.check("CK24 with its first part lost nothing of a reply is shown", phone.shown.count == 1)
        lab.advance(20)
        log.check("CK25 the resend completes it: shown once, whole", phone.shown.count == 2 && sameBytes(phone.shown.last?.text, long))
    }
}
