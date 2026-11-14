# BrigliaLink test vectors (`BrigliaLink/Vectors/`): where each file comes from

`briglia __phonelink-selftest` checks BrigliaLink against these files. The SHA-256 of every file is pinned in
`BrigliaLink/Sources/BrigliaLink/SelfCheck+Pins.swift`; a file that differs is not used and the selftest fails, and
so does any other file in that directory (which is why this note lives next to it, not in it).
`python3 scripts/phonelink_vectors.py verify` compares the pins with the files and re-derives the generated ones.

Every key in these files is a published test key, an example key printed in a NIP, or derived from a label by
SHA-256. None is a credential.

| File | What it is | Source | SHA-256 |
| --- | --- | --- | --- |
| `bip340-test-vectors.csv` | The official BIP-340 vectors (19 rows), unchanged | `bitcoin/bips`, `bip-0340/test-vectors.csv`, last changed in commit `200f9b26fe0a2f235a2af8b30c4be9f12f6bc9cb` (2023-04-20); downloaded 2026-11-14 | `34c9d1d9c3a88d524bc80778540dc43f8306ec249a7485293063c376db851c2d` |
| `nip44.vectors.json` | The official NIP-44 vectors, unchanged | `paulmillr/nip44`, `nip44.vectors.json`, commit `1f8dba1707d065b39329b75012a13a6d1d8124f5` (2023-12-19); downloaded 2026-11-14. The checksum is the one NIP-44 itself prints | `269ed0f69e4c192512cc779e78c555090cebc7c785b609e338a62afc3ce25040` |
| `rfc8439-chacha20.json` | The ChaCha20 vectors of RFC 8439: §2.3.2, §2.4.2, Appendix A.1 (#1–#5) and A.2 (#1–#3) | Extracted from `https://www.rfc-editor.org/rfc/rfc8439.txt` (SHA-256 `25bef70fbf7a07ff45c2fe4cb7c6ce954eac687413d8610603268b4e4415324c`) by `scripts/phonelink_vectors.py rfc8439`, which also checks each vector against OpenSSL's ChaCha20 | `276701742fb8e4d6de35ef1f340712ca7194dbb326f5e44b784b24c94ac4d3a0` |
| `nip-examples.json` | The three gift wraps printed as worked examples in NIP-59 and NIP-17, with the example keys printed next to them | `nostr-protocol/nips` at commit `1fb3a95f112920a05092ae030adf3d490fc2e9d1` (2026-11-12), files `59.md` and `17.md`, extracted by `scripts/phonelink_vectors.py nip-examples` | `fc4d22381ca8358d4626ddc968a8d7b84359fdd9f689d9a0f0d90704648747db` |
| `cross-python.json` | Valid payloads, events and gift wraps built by the second implementation (pure-Python BIP-340, `hashlib`/`hmac`, OpenSSL ChaCha20 through the `cryptography` package), with the random bytes it used | `scripts/phonelink_vectors.py cross-python` (deterministic) | `78b8d521f5e0f9f62c8700f575f123ced95b3195f583274bc938e8256f21920b` |
| `cross-swift.json` | Four gift wraps built by BrigliaLink with fresh system randomness, written only after the second implementation verified and opened each one | `scripts/phonelink_vectors.py cross-swift <briglia>` (2026-11-14, macOS debug build). Not reproducible by design: regenerate deliberately and update the pin | `08c9a90e8ce6646f566431795ed554117652e4d997bb1922c679e530c5e8199e` |

Three more official values are constants in `SelfCheck+NIP44.swift`, not a file: the checksums of the
"Extended length prefix test vectors" table in the text of NIP-44 (same `nips` commit).

The official vectors decide what is valid and what must be refused. The second implementation is used for valid
messages only.
