# OpenSSL 3 cross-check of the installer's Ed25519 verifier (plan §35.4)

Run 2026-12-06 with `scripts/installer_signature_test.py` on the verifier core embedded in
`scripts/get-briglia.sh` (TweetNaCl-js 0.14.5 verify path + `S < L` + canonical `y`).

| Where the signatures were made | OpenSSL | Keys | Cases | Result |
|---|---|---|---|---|
| Hetzner cpx42, Ubuntu 24.04 x86_64 | 3.0.13 (30 Jan 2024) | 3,000 | 12,000 | the core's verdict equals OpenSSL's for every case |
| Hetzner cax31, Ubuntu 24.04 arm64 | 3.0.13 (30 Jan 2024) | 2,000 | 8,000 | the core's verdict equals OpenSSL's for every case |

Each key signs one random message (lengths 1, 2, 31, 64, 111, 112, 127, 128, 129, 1000 or random up to 5,000
bytes; the empty message is covered by RFC 8032 TEST 1 because OpenSSL 3.0's `pkeyutl` refuses empty input).
Each signature is checked as made, with one signature bit flipped, with one message bit flipped, and with
`S + L` (the malleable form). OpenSSL accepted all genuine signatures and rejected every altered one; the
core agreed on all 20,000 cases. Verification of the core ran under node on macOS.

Also passing on the same core: the RFC 8032 TEST 1–3 vectors and all 210 Wycheproof `ed25519_test.json`
cases (`scripts/fixtures/wycheproof/`); the installer end-to-end on macOS (11 checks).

Reproduce:
```
python3 scripts/installer_signature_test.py gen-openssl 3000 /tmp/x.json   # Linux with OpenSSL 3
python3 scripts/installer_signature_test.py crosscheck /tmp/x.json          # node or osascript
python3 scripts/installer_signature_test.py core
python3 scripts/installer_signature_test.py e2e                             # macOS
python3 scripts/installer_signature_test.py nondarwin-identity
```
