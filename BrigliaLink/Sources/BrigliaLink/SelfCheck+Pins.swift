extension BrigliaLinkSelfCheck {
    /// SHA-256 of every vector file (BrigliaLink/Vectors; where each comes
    /// from is in BrigliaLink/VECTORS.md). The first two are
    /// the official files, unchanged: BIP-340's `test-vectors.csv`
    /// (bitcoin/bips) and `nip44.vectors.json` (paulmillr/nip44), whose
    /// checksum is the one printed in NIP-44 itself. The others are produced
    /// by scripts/phonelink_vectors.py from the RFC 8439 text, from the NIP
    /// texts, by the second implementation, and (cross-swift.json) by this
    /// module with the second implementation as the reader;
    /// `phonelink_vectors.py verify` compares this table with the files.
    static let pinnedFiles: [(String, String)] = [
        ("bip340-test-vectors.csv", "34c9d1d9c3a88d524bc80778540dc43f8306ec249a7485293063c376db851c2d"),
        ("nip44.vectors.json", "269ed0f69e4c192512cc779e78c555090cebc7c785b609e338a62afc3ce25040"),
        ("rfc8439-chacha20.json", "276701742fb8e4d6de35ef1f340712ca7194dbb326f5e44b784b24c94ac4d3a0"),
        ("nip-examples.json", "fc4d22381ca8358d4626ddc968a8d7b84359fdd9f689d9a0f0d90704648747db"),
        ("cross-python.json", "78b8d521f5e0f9f62c8700f575f123ced95b3195f583274bc938e8256f21920b"),
        ("cross-swift.json", "08c9a90e8ce6646f566431795ed554117652e4d997bb1922c679e530c5e8199e"),
    ]

    static func checkPins(_ log: CheckLog) {
        for (name, digest) in pinnedFiles {
            let actual = log.files[name].map { LinkHex.encode(LinkDigest.sha256($0)) } ?? "missing"
            log.check("PIN \(name) is the pinned file", actual == digest, "SHA-256 \(actual)")
        }
        let unexpected = log.files.keys.filter { name in !pinnedFiles.contains { LinkText.same($0.0, name) } }.sorted()
        log.check("PIN the vector directory holds the pinned files and no other visible file", unexpected.isEmpty,
                  "not pinned: \(unexpected.joined(separator: ", "))")
    }
}
