extension BrigliaLinkSelfCheck {
    /// SHA-256 of every vector file (BrigliaLink/Vectors). The first two are
    /// the official files, unchanged: BIP-340's `test-vectors.csv`
    /// (bitcoin/bips) and `nip44.vectors.json` (paulmillr/nip44), whose
    /// checksum is the one printed in NIP-44 itself. The others are produced
    /// by scripts/phonelink_vectors.py from the RFC 8439 text, from the NIP
    /// texts, and by the second implementation; `phonelink_vectors.py
    /// verify` compares this table with the files.
    static let pinnedFiles: [(String, String)] = [
        ("bip340-test-vectors.csv", "34c9d1d9c3a88d524bc80778540dc43f8306ec249a7485293063c376db851c2d"),
        ("nip44.vectors.json", "269ed0f69e4c192512cc779e78c555090cebc7c785b609e338a62afc3ce25040"),
        ("rfc8439-chacha20.json", "276701742fb8e4d6de35ef1f340712ca7194dbb326f5e44b784b24c94ac4d3a0"),
        ("nip-examples.json", "fc4d22381ca8358d4626ddc968a8d7b84359fdd9f689d9a0f0d90704648747db"),
        ("cross-python.json", "78b8d521f5e0f9f62c8700f575f123ced95b3195f583274bc938e8256f21920b"),
    ]

    static func checkPins(_ log: CheckLog) {
        for (name, digest) in pinnedFiles {
            let actual = log.files[name].map { LinkHex.encode(LinkDigest.sha256($0)) } ?? "missing"
            log.check("PIN \(name) is the pinned file", actual == digest, "SHA-256 \(actual)")
        }
        log.check("PIN no unexpected vector file", log.files.keys.allSatisfy { name in pinnedFiles.contains { $0.0 == name } })
    }
}
