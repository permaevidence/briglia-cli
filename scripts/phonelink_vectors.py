#!/usr/bin/env python3
"""Test vectors and cross-implementation fixtures for BrigliaLink (phone channel, stage S2).

BrigliaLink/Vectors/ holds what `briglia __phonelink-selftest` checks against:

  bip340-test-vectors.csv   official, unchanged (bitcoin/bips)
  nip44.vectors.json        official, unchanged (paulmillr/nip44; checksum in NIP-44)
  rfc8439-chacha20.json     the ChaCha20 vectors of RFC 8439, extracted from the RFC text by `rfc8439`
  nip-examples.json         the worked examples of NIP-59 and NIP-17, extracted by `nip-examples`
  cross-python.json         valid messages built by the SECOND implementation in this file, by `cross-python`
  cross-swift.json          gift wraps built by BrigliaLink and opened by the second implementation, by `cross-swift`

The second implementation is deliberately unrelated to BrigliaLink's code:
BIP-340 in pure Python (the BIP's reference algorithm, big integers), HMAC and
HKDF from hashlib/hmac, ChaCha20 from the `cryptography` package (OpenSSL),
JSON from json.dumps. It only ever produces VALID messages; what must be
refused is decided by the official vectors, never by this file.

Both directions:
  * Python -> Swift: `cross-python.json` is checked in. The selftest decrypts
    every message AND, replaying the recorded random bytes, must rebuild every
    payload, event and gift wrap byte for byte.
  * Swift -> Python: `cross-swift <briglia>` asks the binary for gift wraps
    made with fresh system randomness, opens them here, and only then writes
    them to `cross-swift.json` (checked in; the selftest opens them again, so
    wraps of this build stay readable by later ones). `live <briglia>` does
    the same check at any time without writing anything.

Usage:
  phonelink_vectors.py rfc8439 <rfc8439.txt>          write rfc8439-chacha20.json
  phonelink_vectors.py nip-examples <59.md> <17.md>   write nip-examples.json
  phonelink_vectors.py cross-python                   write cross-python.json
  phonelink_vectors.py cross-swift <briglia>          write cross-swift.json (Swift-made wraps this file could open)
  phonelink_vectors.py live <briglia> [N]             open N Swift-made wraps here (default 8)
  phonelink_vectors.py verify [<briglia>]             fixtures reproduce, pins match, and `live` when a binary is given
  phonelink_vectors.py pins                           print the checksums the selftest must pin

`rfc8439`, `nip-examples` (decryption of the examples), `cross-python`,
`cross-swift`, `live` and `verify` need the `cryptography` package. The selftest itself does not.
"""
import base64
import hashlib
import hmac
import json
import os
import re
import struct
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VECTORS = os.path.join(ROOT, "BrigliaLink", "Vectors")
PINS_SWIFT = os.path.join(ROOT, "BrigliaLink", "Sources", "BrigliaLink", "SelfCheck+Pins.swift")
RFC8439_SHA256 = "25bef70fbf7a07ff45c2fe4cb7c6ce954eac687413d8610603268b4e4415324c"
FILES = ["bip340-test-vectors.csv", "nip44.vectors.json", "rfc8439-chacha20.json", "nip-examples.json",
         "cross-python.json", "cross-swift.json"]


def sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def compact(value):
    """The JSON text every Nostr implementation hashes: no whitespace, UTF-8 verbatim."""
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


# ---------------------------------------------------------------- secp256k1 / BIP-340 (pure Python)
P = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F
N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
G = (0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
     0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8)


def point_add(a, b):
    if a is None:
        return b
    if b is None:
        return a
    if a[0] == b[0] and a[1] != b[1]:
        return None
    if a == b:
        lam = (3 * a[0] * a[0] * pow(2 * a[1], P - 2, P)) % P
    else:
        lam = ((b[1] - a[1]) * pow(b[0] - a[0], P - 2, P)) % P
    x = (lam * lam - a[0] - b[0]) % P
    return (x, (lam * (a[0] - x) - a[1]) % P)


def point_mul(point, k):
    result = None
    for i in range(256):
        if (k >> i) & 1:
            result = point_add(result, point)
        point = point_add(point, point)
    return result


def b32(x):
    return x.to_bytes(32, "big")


def lift_x(x):
    if x >= P:
        return None
    y_sq = (pow(x, 3, P) + 7) % P
    y = pow(y_sq, (P + 1) // 4, P)
    if pow(y, 2, P) != y_sq:
        return None
    return (x, y if y & 1 == 0 else P - y)


def tagged_hash(tag, msg):
    t = hashlib.sha256(tag.encode()).digest()
    return hashlib.sha256(t + t + msg).digest()


def valid_secret(sec):
    return len(sec) == 32 and 1 <= int.from_bytes(sec, "big") <= N - 1


def public_point(sec):
    return point_mul(G, int.from_bytes(sec, "big"))


def pubkey(sec):
    return b32(public_point(sec)[0])


def schnorr_sign(msg, sec, aux):
    d0 = int.from_bytes(sec, "big")
    point = point_mul(G, d0)
    d = d0 if point[1] % 2 == 0 else N - d0
    t = bytes(a ^ b for a, b in zip(b32(d), tagged_hash("BIP0340/aux", aux)))
    k0 = int.from_bytes(tagged_hash("BIP0340/nonce", t + b32(point[0]) + msg), "big") % N
    assert k0 != 0
    r = point_mul(G, k0)
    k = N - k0 if r[1] % 2 else k0
    e = int.from_bytes(tagged_hash("BIP0340/challenge", b32(r[0]) + b32(point[0]) + msg), "big") % N
    sig = b32(r[0]) + b32((k + e * d) % N)
    assert schnorr_verify(msg, b32(point[0]), sig)
    return sig


def schnorr_verify(msg, pub, sig):
    if len(pub) != 32 or len(sig) != 64:
        return False
    point = lift_x(int.from_bytes(pub, "big"))
    r = int.from_bytes(sig[:32], "big")
    s = int.from_bytes(sig[32:], "big")
    if point is None or r >= P or s >= N:
        return False
    e = int.from_bytes(tagged_hash("BIP0340/challenge", sig[:32] + pub + msg), "big") % N
    result = point_add(point_mul(G, s), point_mul(point, N - e))
    return result is not None and result[1] % 2 == 0 and result[0] == r


# ---------------------------------------------------------------- NIP-44 v2
def chacha20(key, nonce12, data, counter=0):
    from cryptography.hazmat.primitives.ciphers import Cipher, algorithms
    cipher = Cipher(algorithms.ChaCha20(key, struct.pack("<I", counter) + nonce12), mode=None).encryptor()
    return cipher.update(data) + cipher.finalize()


def conversation_key(sec, pub_hex):
    point = lift_x(int.from_bytes(bytes.fromhex(pub_hex), "big"))
    shared_x = b32(point_mul(point, int.from_bytes(sec, "big"))[0])
    return hmac.new(b"nip44-v2", shared_x, hashlib.sha256).digest()


def hkdf_expand(prk, info, length):
    out, block, index = b"", b"", 1
    while len(out) < length:
        block = hmac.new(prk, block + info + bytes([index]), hashlib.sha256).digest()
        out += block
        index += 1
    return out[:length]


def padded_len(n):
    if n <= 32:
        return 32
    next_power = 1 << ((n - 1).bit_length())
    chunk = 32 if next_power <= 256 else next_power // 8
    return chunk * ((n - 1) // chunk + 1)


def nip44_encrypt(plaintext, conv, nonce):
    keys = hkdf_expand(conv, nonce, 76)
    data = plaintext.encode("utf-8")
    assert 1 <= len(data) <= 65535
    padded = struct.pack(">H", len(data)) + data + b"\x00" * (padded_len(len(data)) - len(data))
    ciphertext = chacha20(keys[:32], keys[32:44], padded)
    mac = hmac.new(keys[44:76], nonce + ciphertext, hashlib.sha256).digest()
    return base64.b64encode(b"\x02" + nonce + ciphertext + mac).decode()


def nip44_decrypt(payload, conv):
    raw = base64.b64decode(payload, validate=True)
    assert raw[0] == 2 and len(raw) >= 99
    nonce, ciphertext, mac = raw[1:33], raw[33:-32], raw[-32:]
    keys = hkdf_expand(conv, nonce, 76)
    assert hmac.compare_digest(mac, hmac.new(keys[44:76], nonce + ciphertext, hashlib.sha256).digest()), "bad mac"
    padded = chacha20(keys[:32], keys[32:44], ciphertext)
    length = struct.unpack(">H", padded[:2])[0]
    assert length >= 1 and len(padded) == 2 + padded_len(length)
    return padded[2:2 + length].decode("utf-8")


# ---------------------------------------------------------------- events
def event_id(pub, created_at, kind, tags, content):
    return sha256_hex(compact([0, pub, created_at, kind, tags, content]).encode("utf-8"))


def sign_event(sec, kind, tags, content, created_at, aux):
    pub = pubkey(sec).hex()
    eid = event_id(pub, created_at, kind, tags, content)
    sig = schnorr_sign(bytes.fromhex(eid), sec, aux).hex()
    # member order = BrigliaLink's `NostrEvent.encoded()`
    return {"id": eid, "pubkey": pub, "created_at": created_at, "kind": kind, "tags": tags, "content": content,
            "sig": sig}


def check_event(event):
    eid = event_id(event["pubkey"], event["created_at"], event["kind"], event["tags"], event["content"])
    assert eid == event["id"], "event id"
    assert schnorr_verify(bytes.fromhex(event["id"]), bytes.fromhex(event["pubkey"]), bytes.fromhex(event["sig"])), "sig"


def make_rumor(pub, kind, tags, content, created_at):
    return {"id": event_id(pub, created_at, kind, tags, content), "pubkey": pub, "created_at": created_at,
            "kind": kind, "tags": tags, "content": content}


def open_wrap(recipient_sec, wrap):
    """Opens a gift wrap the way a recipient does. Returns (seal, rumor)."""
    check_event(wrap)
    assert wrap["kind"] in (1059, 21059)
    seal = json.loads(nip44_decrypt(wrap["content"], conversation_key(recipient_sec, wrap["pubkey"])))
    check_event(seal)
    assert seal["kind"] == 13 and seal["tags"] == []
    rumor = json.loads(nip44_decrypt(seal["content"], conversation_key(recipient_sec, seal["pubkey"])))
    assert "sig" not in rumor and rumor["pubkey"] == seal["pubkey"]
    assert event_id(rumor["pubkey"], rumor["created_at"], rumor["kind"], rumor["tags"], rumor["content"]) == rumor["id"]
    return seal, rumor


# ---------------------------------------------------------------- deterministic "random" bytes for fixtures
class Tape:
    """Bytes in the order BrigliaLink consumes its entropy, recorded so the
    selftest can replay them (`ReplayEntropy`)."""

    def __init__(self, label):
        self.label = label
        self.counter = 0
        self.recorded = b""

    def raw(self, count):
        out = b""
        while len(out) < count:
            out += hashlib.sha256(f"briglia-link-fixture/{self.label}/{self.counter}".encode()).digest()
            self.counter += 1
        return out[:count]

    def take(self, count):
        data = self.raw(count)
        self.recorded += data
        return data

    def secret(self):
        # mirrors LinkSecretKey.generate: a draw outside 1...n-1 is drawn again
        while True:
            data = self.take(32)
            if valid_secret(data):
                return data

    def jitter(self, upper=600):
        # mirrors LinkWire.uniform(upTo:): 8 bytes big-endian, rejection sampling
        span = upper + 1
        limit = (2 ** 64 - 1) - (2 ** 64 - 1) % span
        while True:
            candidate = int.from_bytes(self.take(8), "big")
            if candidate < limit:
                return candidate % span


def fixture_secret(label):
    counter = 0
    while True:
        data = hashlib.sha256(f"briglia-link-fixture-key/{label}/{counter}".encode()).digest()
        if valid_secret(data):
            return data
        counter += 1


def build_wrap(author, recipient_pub, rumor, kind, now, tape):
    """Mirror of GiftWrap.assemble, in its entropy order: nonce, jitter, aux
    (seal); one-time key, nonce, jitter, aux (wrap)."""
    seal_payload = nip44_encrypt(compact(rumor), conversation_key(author, recipient_pub), tape.take(32))
    seal_at = max(0, now - tape.jitter())
    seal = sign_event(author, 13, [], seal_payload, seal_at, tape.take(32))
    one_time = tape.secret()
    wrap_payload = nip44_encrypt(compact(seal), conversation_key(one_time, recipient_pub), tape.take(32))
    tags = [["p", recipient_pub]]
    if kind == 1059:
        tags.append(["expiration", str(now + 7 * 24 * 3600)])
    wrap_at = max(0, now - tape.jitter())
    return sign_event(one_time, kind, tags, wrap_payload, wrap_at, tape.take(32)), seal


TRICKY = ("line\nbreak\ttab \"quoted\" back\\slash \r\b\f control:\u0001\u001f del:\u007f slash:/ </script> "
          "accents: perché già    emoji: \U0001F434❤️ cjk: 日本語")


def cross_python():
    out = {
        "about": "Valid messages built by the second implementation (scripts/phonelink_vectors.py cross-python). "
                 "Every key is derived from a label by SHA-256; none is a real secret.",
        "implementation": "pure-Python BIP-340, hashlib HMAC/HKDF, ChaCha20 from the cryptography package (OpenSSL), "
                          "json.dumps",
        "payloads": [], "events": [], "wraps": [],
    }
    # --- NIP-44 payloads
    sec1, sec2 = fixture_secret("payload-a"), fixture_secret("payload-b")
    conv = conversation_key(sec1, pubkey(sec2).hex())
    assert conv == conversation_key(sec2, pubkey(sec1).hex())
    texts = [("one byte", "a"), ("32 bytes", "b" * 32), ("33 bytes", "c" * 33),
             ("multibyte", ("è日\U0001F434" * 150)), ("escapes", TRICKY),
             ("largest", "z" * 65535)]
    for index, (name, text) in enumerate(texts):
        nonce = hashlib.sha256(f"briglia-link-fixture-nonce/{index}".encode()).digest()
        payload = nip44_encrypt(text, conv, nonce)
        assert nip44_decrypt(payload, conv) == text
        entry = {"name": name, "sec1": sec1.hex(), "sec2": sec2.hex(), "conversation_key": conv.hex(),
                 "nonce": nonce.hex()}
        if len(text.encode()) > 4096:
            entry.update({"repeat": text[0], "count": len(text), "payload_sha256": sha256_hex(payload.encode())})
        else:
            entry.update({"plaintext": text, "payload": payload})
        out["payloads"].append(entry)

    # --- signed events (ids over awkward strings; AUTH; deletion)
    signer = fixture_secret("event-signer")
    now = 1_794_000_000
    cases = [
        ("plain note", 1, [], "hello", now),
        ("awkward content", 1, [["t", "quote\"and\\slash"], ["e", "0" * 64, "wss://relay.example/"]], TRICKY, now),
        ("empty content, many tags", 30078, [["d", ""], ["a", "b", "c", "d"]], "", 0),
        ("auth", 22242, [["relay", "wss://relay.example/"], ["challenge", "challenge-0123456789"]], "", now),
        ("deletion", 5, [["e", "ab" * 32], ["e", "cd" * 32], ["k", "1059"]], "", now),
    ]
    for index, (name, kind, tags, content, created_at) in enumerate(cases):
        aux = hashlib.sha256(f"briglia-link-fixture-aux/{index}".encode()).digest()
        event = sign_event(signer, kind, tags, content, created_at, aux)
        check_event(event)
        out["events"].append({"name": name, "secret": signer.hex(), "aux": aux.hex(), "event_json": compact(event)})

    # --- gift wraps
    parities = set()
    wrap_cases = [
        ("text, stored", 14, "Hello from the second implementation.", [], 1059),
        ("awkward text with Briglia Link tags, stored", 14, TRICKY,
         [["bl", "1"], ["mid", "m-0001"], ["seq", "7"], ["ts", "1794000000123"], ["role", "assistant"]], 1059),
        ("24,000 bytes of text, stored", 14, "0123456789abcdef" * 1500, [], 1059),
        ("file, stored", 15, "https://blobs.example/" + "ab" * 32,
         [["file-type", "image/jpeg"], ["encryption-algorithm", "aes-gcm"], ["decryption-key", "11" * 32],
          ["decryption-nonce", "22" * 12], ["x", "ab" * 32], ["ox", "cd" * 32], ["size", "123456"],
          ["dim", "640x480"], ["fallback", "https://other.example/" + "ab" * 32]], 1059),
        ("status, ephemeral", 14, "typing", [], 21059),
        ("text, stored, other key parities", 14, "parity", [], 1059),
    ]
    for index, (name, kind, content, extra, wrap_kind) in enumerate(wrap_cases):
        # Walk through labels until the pair shows a parity combination not seen yet.
        attempt = 0
        while True:
            author = fixture_secret(f"wrap-author-{index}-{attempt}")
            recipient = fixture_secret(f"wrap-recipient-{index}-{attempt}")
            combo = (public_point(author)[1] & 1, public_point(recipient)[1] & 1)
            if combo not in parities or len(parities) == 4:
                break
            attempt += 1
        parities.add(combo)
        recipient_pub = pubkey(recipient).hex()
        rumor = make_rumor(pubkey(author).hex(), kind, [["p", recipient_pub]] + extra, content, now + index)
        tape = Tape(f"wrap-{index}")
        wrap, seal = build_wrap(author, recipient_pub, rumor, wrap_kind, now + index, tape)
        opened_seal, opened_rumor = open_wrap(recipient, wrap)
        assert opened_seal == seal and opened_rumor == rumor
        assert len(compact(wrap).encode()) <= 60000, name
        out["wraps"].append({
            "name": name, "author_secret": author.hex(), "recipient_secret": recipient.hex(), "now": now + index,
            "delivery": "durable" if wrap_kind == 1059 else "ephemeral", "entropy": tape.recorded.hex(),
            "rumor_json": compact(rumor), "seal_pubkey": seal["pubkey"], "wrap_json": compact(wrap),
        })
    assert len(parities) >= 3, f"key parity coverage: {sorted(parities)}"
    return json.dumps(out, indent=1, ensure_ascii=False) + "\n"


# ---------------------------------------------------------------- RFC 8439
DUMP = re.compile(r"^\s+(\d{3})  ((?:[0-9a-f]{2} ?)+)")
LABEL = re.compile(r"^\s*(Key|Nonce|Plaintext|Ciphertext|Keystream|Serialized Block|Plaintext Sunscreen|"
                   r"Ciphertext Sunscreen)\s*:\s*$")
COUNTER = re.compile(r"^\s*(?:Initial )?Block Counter = (\d+)\s*$")


def rfc_dumps(lines):
    """[(label, bytes)] and counters, in order, from labelled hex dumps. A
    dump may continue over a page break; its offsets must be continuous."""
    items = []
    current = None
    for line in lines:
        label = LABEL.match(line)
        counter = COUNTER.match(line)
        dump = DUMP.match(line)
        if label:
            current = [label.group(1), bytearray()]
            items.append(current)
        elif counter:
            items.append(["Counter", int(counter.group(1))])
            current = None
        elif dump and current is not None:
            assert int(dump.group(1)) == len(current[1]), f"offset {dump.group(1)} in {current[0]}"
            current[1] += bytes.fromhex(dump.group(2).replace(" ", ""))
        elif line.strip().startswith("Test Vector #") or line.strip().startswith("ChaCha state"):
            current = None
    return [(label, bytes(value) if isinstance(value, bytearray) else value) for label, value in items]


def rfc8439(path):
    data = open(path, "rb").read()
    assert sha256_hex(data) == RFC8439_SHA256, "this is not the RFC 8439 text the extraction was written for"
    lines = data.decode("ascii").split("\n")

    def section(start, end):
        a = next(i for i, l in enumerate(lines) if l.startswith(start))
        b = next(i for i, l in enumerate(lines) if l.startswith(end) and i > a)
        return lines[a:b]

    out = {"source": {"document": "RFC 8439, ChaCha20 and Poly1305 for IETF Protocols",
                      "url": "https://www.rfc-editor.org/rfc/rfc8439.txt", "sha256": RFC8439_SHA256,
                      "extractedBy": "scripts/phonelink_vectors.py rfc8439"},
           "block": [], "encryption": []}
    key_0_31 = bytes(range(32))
    # 2.3.2 and 2.4.2 state their inputs in prose; the outputs are dumps.
    s232 = dict(rfc_dumps(section("2.3.2.  Test Vector", "2.4.  The ChaCha20")))
    out["block"].append({"name": "2.3.2", "key": key_0_31.hex(), "nonce": "000000090000004a00000000", "counter": 1,
                         "keystream": s232["Serialized Block"].hex()})
    s242 = dict(rfc_dumps(section("2.4.2.  Example and Test", "2.5.  The Poly1305")))
    out["encryption"].append({"name": "2.4.2", "key": key_0_31.hex(), "nonce": "000000000000004a00000000",
                              "counter": 1, "plaintext": s242["Plaintext Sunscreen"].hex(),
                              "ciphertext": s242["Ciphertext Sunscreen"].hex()})

    def vectors(items, last):
        group = {}
        for label, value in items:
            group[label] = value
            if label == last:
                yield group
                group = {}

    for index, v in enumerate(vectors(rfc_dumps(section("A.1.  The ChaCha20 Block", "A.2.  ChaCha20 Enc")), "Keystream")):
        out["block"].append({"name": f"A.1 #{index + 1}", "key": v["Key"].hex(), "nonce": v["Nonce"].hex(),
                             "counter": v["Counter"], "keystream": v["Keystream"].hex()})
    for index, v in enumerate(vectors(rfc_dumps(section("A.2.  ChaCha20 Enc", "A.3.  Poly1305")), "Ciphertext")):
        out["encryption"].append({"name": f"A.2 #{index + 1}", "key": v["Key"].hex(), "nonce": v["Nonce"].hex(),
                                  "counter": v["Counter"], "plaintext": v["Plaintext"].hex(),
                                  "ciphertext": v["Ciphertext"].hex()})
    assert len(out["block"]) == 6 and len(out["encryption"]) == 4, (len(out["block"]), len(out["encryption"]))
    for v in out["block"]:
        assert len(bytes.fromhex(v["key"])) == 32 and len(bytes.fromhex(v["nonce"])) == 12
        assert len(bytes.fromhex(v["keystream"])) == 64
        assert chacha20(bytes.fromhex(v["key"]), bytes.fromhex(v["nonce"]), bytes(64), v["counter"]).hex() == v["keystream"]
    for v in out["encryption"]:
        assert len(v["plaintext"]) == len(v["ciphertext"]) > 0
        assert chacha20(bytes.fromhex(v["key"]), bytes.fromhex(v["nonce"]), bytes.fromhex(v["plaintext"]),
                        v["counter"]).hex() == v["ciphertext"]
    return json.dumps(out, indent=1) + "\n"


# ---------------------------------------------------------------- NIP examples
BECH32 = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"


def nsec_bytes(text):
    assert text.startswith("nsec1")
    values = [BECH32.index(c) for c in text[5:]][:-6]
    acc = bits = 0
    out = bytearray()
    for value in values:
        acc = (acc << 5) | value
        bits += 5
        while bits >= 8:
            bits -= 8
            out.append((acc >> bits) & 0xFF)
    assert len(out) == 32
    return bytes(out)


def loose_json_blocks(text):
    found = []
    for block in re.findall(r"```json\n(.*?)```", text, re.S):
        try:
            found.append(json.loads(re.sub(r",(\s*[}\]])", r"\1", block)))   # the NIPs leave trailing commas
        except ValueError:
            pass
    return found


def nip_examples(path59, path17):
    text59 = open(path59, encoding="utf-8").read()
    text17 = open(path17, encoding="utf-8").read()
    out = {"source": {"repository": "https://github.com/nostr-protocol/nips", "files": {
        "59.md": sha256_hex(text59.encode()), "17.md": sha256_hex(text17.encode())},
        "extractedBy": "scripts/phonelink_vectors.py nip-examples",
        "note": "Gift wraps printed in the NIPs with the example keys printed next to them (published test keys). "
                "The expected rumor is what the second implementation in that script decrypts."},
        "wraps": []}
    secret59 = re.search(r"Recipient private key: `([0-9a-f]{64})`", text59).group(1)
    secrets = [("NIP-59 example", bytes.fromhex(secret59))]
    secrets += [(f"NIP-17 example ({n[:12]}…)", nsec_bytes(n)) for n in re.findall(r"nsec1[0-9a-z]{58}", text17)]
    wraps = [("NIP-59", w) for w in loose_json_blocks(text59)] + [("NIP-17", w) for w in loose_json_blocks(text17)]
    for origin, wrap in wraps:
        if not (isinstance(wrap, dict) and wrap.get("kind") == 1059 and re.fullmatch(r"[0-9a-f]{64}", wrap.get("id", ""))):
            continue
        recipient = wrap["tags"][0][1]
        owner = [(name, sec) for name, sec in secrets if pubkey(sec).hex() == recipient]
        assert len(owner) == 1, f"no example key for {recipient}"
        ordered = {k: wrap[k] for k in ("id", "pubkey", "created_at", "kind", "tags", "content", "sig")}
        seal, rumor = open_wrap(owner[0][1], ordered)
        out["wraps"].append({"name": f"{origin} example wrap {wrap['id'][:8]}", "recipient_secret": owner[0][1].hex(),
                             "wrap_json": compact(ordered), "seal_pubkey": seal["pubkey"],
                             "rumor_json": compact({k: rumor[k] for k in ("id", "pubkey", "created_at", "kind", "tags", "content")})})
    assert len(out["wraps"]) == 3, len(out["wraps"])
    return json.dumps(out, indent=1, ensure_ascii=False) + "\n"


# ---------------------------------------------------------------- live: Swift -> Python
def emit(binary, count):
    result = subprocess.run([binary, "__phonelink-selftest", "--emit-wraps", str(count)], capture_output=True,
                            text=True, timeout=300)
    assert result.returncode == 0, result.stdout[-400:] + result.stderr[-400:]
    return json.loads(result.stdout)


def live(binary, count=8):
    return live_check(emit(binary, count), count)


def cross_swift(binary):
    cases = emit(binary, 4)
    live_check(cases, 4)
    version = subprocess.run([binary, "--version"], capture_output=True, text=True, timeout=60).stdout.strip()
    out = {
        "about": "Gift wraps built by BrigliaLink with fresh system randomness and throwaway keys "
                 "(briglia __phonelink-selftest --emit-wraps), written here only after the second implementation "
                 "(scripts/phonelink_vectors.py) verified and opened every one. None of the keys is a real secret.",
        "madeBy": f"briglia {version} ({sys.platform})",
        "wraps": cases,
    }
    return json.dumps(out, indent=1, ensure_ascii=False) + "\n"


def live_check(cases, count):
    assert len(cases) == count, f"{len(cases)} cases"
    for case in cases:
        wrap = json.loads(case["wrap_json"])
        assert compact(wrap) == case["wrap_json"], "Swift's event text is not the canonical JSON text"
        seal, rumor = open_wrap(bytes.fromhex(case["recipient_secret"]), wrap)
        assert seal["pubkey"] == case["author_pubkey"], "seal signer"
        assert rumor["content"] == case["text"] and rumor["kind"] == case["kind"], "rumor"
        assert wrap["kind"] == (1059 if case["delivery"] == "durable" else 21059)
        assert wrap["tags"][0] == ["p", pubkey(bytes.fromhex(case["recipient_secret"])).hex()]
    return len(cases)


# ---------------------------------------------------------------- pins
def pins():
    return {name: sha256_hex(open(os.path.join(VECTORS, name), "rb").read()) for name in FILES}


def pinned_in_swift():
    text = open(PINS_SWIFT, encoding="utf-8").read()
    return dict(re.findall(r'\("([A-Za-z0-9.\-]+)", "([0-9a-f]{64})"\)', text))


def main(argv):
    if len(argv) >= 3 and argv[1] == "rfc8439":
        text = rfc8439(argv[2])
        open(os.path.join(VECTORS, "rfc8439-chacha20.json"), "w").write(text)
    elif len(argv) >= 4 and argv[1] == "nip-examples":
        text = nip_examples(argv[2], argv[3])
        open(os.path.join(VECTORS, "nip-examples.json"), "w", encoding="utf-8").write(text)
    elif len(argv) >= 2 and argv[1] == "cross-python":
        open(os.path.join(VECTORS, "cross-python.json"), "w", encoding="utf-8").write(cross_python())
    elif len(argv) >= 3 and argv[1] == "cross-swift":
        open(os.path.join(VECTORS, "cross-swift.json"), "w", encoding="utf-8").write(cross_swift(argv[2]))
    elif len(argv) >= 3 and argv[1] == "live":
        n = live(argv[2], int(argv[3]) if len(argv) > 3 else 8)
        print(f"live: {n} gift wraps made by {argv[2]} opened by the second implementation")
        return 0
    elif len(argv) >= 3 and argv[1] == "live-check":
        cases = json.load(open(argv[2], encoding="utf-8"))
        print(f"live-check: {live_check(cases, len(cases))} gift wraps from {argv[2]} opened by the second implementation")
        return 0
    elif len(argv) >= 2 and argv[1] == "verify":
        problems = []
        committed = open(os.path.join(VECTORS, "cross-python.json"), encoding="utf-8").read()
        if cross_python() != committed:
            problems.append("cross-python.json is not what `cross-python` produces")
        examples = json.load(open(os.path.join(VECTORS, "nip-examples.json"), encoding="utf-8"))
        for case in examples["wraps"]:
            seal, rumor = open_wrap(bytes.fromhex(case["recipient_secret"]), json.loads(case["wrap_json"]))
            ordered = {k: rumor[k] for k in ("id", "pubkey", "created_at", "kind", "tags", "content")}
            if compact(ordered) != case["rumor_json"] or seal["pubkey"] != case["seal_pubkey"]:
                problems.append(f"nip-examples: {case['name']}")
        swift_made = json.load(open(os.path.join(VECTORS, "cross-swift.json"), encoding="utf-8"))
        try:
            live_check(swift_made["wraps"], 4)
        except AssertionError as error:
            problems.append(f"cross-swift.json: the second implementation cannot open a wrap ({error})")
        chacha = json.load(open(os.path.join(VECTORS, "rfc8439-chacha20.json")))
        for v in chacha["encryption"]:
            if chacha20(bytes.fromhex(v["key"]), bytes.fromhex(v["nonce"]), bytes.fromhex(v["plaintext"]),
                        v["counter"]).hex() != v["ciphertext"]:
                problems.append(f"rfc8439: {v['name']}")
        pinned, actual = pinned_in_swift(), pins()
        for name in FILES:
            if pinned.get(name) != actual[name]:
                problems.append(f"pin of {name}: Swift has {pinned.get(name)}, the file is {actual[name]}")
        if len(argv) >= 3:
            print(f"live: {live(argv[2])} gift wraps made by {argv[2]} opened by the second implementation")
        for problem in problems:
            print("PROBLEM:", problem)
        print("phonelink vectors: " + ("OK" if not problems else f"{len(problems)} problem(s)"))
        return 1 if problems else 0
    elif len(argv) >= 2 and argv[1] == "pins":
        for name, digest in pins().items():
            print(f'        ("{name}", "{digest}"),')
        return 0
    else:
        print(__doc__)
        return 2
    print("written; now run: phonelink_vectors.py pins")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
