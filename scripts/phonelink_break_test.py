#!/usr/bin/env python3
"""Deliberate breaks for BrigliaLink's crypto (phone channel stage S2).

Each entry changes ONE place in BrigliaLink (or one byte of a vector file, or
adds a file to the vector directory, or changes the host's loader) and names
the self-check that must report it: a line `✖ <code> …` in the
output of the selftest, not merely a non-zero exit.

BrigliaLink is its own module with no I/O, so the breaks are built in a small
scratch package: BrigliaLink's sources, the real host command
(TelegramConcierge/CLI/PhoneLinkSelftest.swift) and a one-line `main`.
Its dependencies are the checkouts of the main build (.build/checkouts), by
path: nothing is downloaded. That keeps one break to seconds; the full binary
runs the same checks through the same host file (smoke, and the stage's gate
chain). The repository is never modified; the selftest reads the vector files
of the scratch copy and writes nothing.

Usage: python3 scripts/phonelink_break_test.py [--only C1,N3] [--check-anchors] [--verbose] [--keep DIR]
                                               [--swiftpm-flag=--disable-sandbox]

`--swiftpm-flag` (repeatable) is passed to `swift build`: inside another
sandbox SwiftPM cannot start its own and needs `--disable-sandbox`.
"""
import argparse
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import break_matcher  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
HOST = ROOT / "TelegramConcierge" / "CLI" / "PhoneLinkSelftest.swift"   # copied to Host/ in the scratch package
SRC = "BrigliaLink/Sources/BrigliaLink/"
VEC = "BrigliaLink/Vectors/"
CHACHA, DIGEST, KEYS, NIP44, JSON_, EVENT = (SRC + n for n in (
    "ChaCha20.swift", "LinkDigest.swift", "LinkKeys.swift", "NIP44.swift", "LinkJSON.swift", "NostrEvent.swift"))
WRAP, DM, RELAY, BYTES, PINS = (SRC + n for n in (
    "GiftWrap.swift", "DirectMessage.swift", "RelayEvents.swift", "LinkBytes.swift", "SelfCheck+Pins.swift"))
# Stage S3: the protocol.
RMSG, RCONN, ENV, CSCHEMA, CTYPES, CHUNK, PAIR, INTAKE = (SRC + n for n in (
    "RelayMessage.swift", "RelayConnection.swift", "LinkEnvelope.swift", "ControlSchema.swift", "ControlTypes.swift",
    "Chunking.swift", "Pairing.swift", "LinkIntake.swift"))
ALINK, AIN, AOUT, PHONE, STORE = (SRC + n for n in (
    "AssistantLink.swift", "AssistantLink+Incoming.swift", "AssistantLink+Outgoing.swift", "PhoneLink.swift",
    "LinkStorage.swift"))
# Stage S10: files.
CIPHER = SRC + "BlobCipher.swift"

GATE_THEN_RUMOR = """        guard acceptSigner(signer) else { throw Failure.signerNotAccepted }

        let rumorText: String
        do {
            rumorText = try NIP44.decrypt(seal.content, key: NIP44.conversationKey(secret: recipient, peer: signer))
        } catch let failure as NIP44.Failure {
            throw Failure.sealUndecryptable(failure)
        }
"""
RUMOR_THEN_GATE = """        let rumorText: String
        do {
            rumorText = try NIP44.decrypt(seal.content, key: NIP44.conversationKey(secret: recipient, peer: signer))
        } catch let failure as NIP44.Failure {
            throw Failure.sealUndecryptable(failure)
        }
        guard acceptSigner(signer) else { throw Failure.signerNotAccepted }
"""

CHMOD = object()   # as `old`: the break is a permission change of the directory `rel`, to the octal mode in `new`

# (label, code of the check that must fail, file, old, new, group)
BREAKS = [
    # ---- ChaCha20
    ("C1 quarter round: first rotation 15 instead of 16", "CH1", CHACHA, "rotateLeft(state[d] ^ state[a], 16)", "rotateLeft(state[d] ^ state[a], 15)", "primitives"),
    ("C2 quarter round: second rotation 11 instead of 12", "CH1", CHACHA, "rotateLeft(state[b] ^ state[c], 12)", "rotateLeft(state[b] ^ state[c], 11)", "primitives"),
    ("C3 quarter round: third rotation 9 instead of 8", "CH1", CHACHA, "rotateLeft(state[d] ^ state[a], 8)", "rotateLeft(state[d] ^ state[a], 9)", "primitives"),
    ("C4 quarter round: fourth rotation 6 instead of 7", "CH1", CHACHA, "rotateLeft(state[b] ^ state[c], 7)", "rotateLeft(state[b] ^ state[c], 6)", "primitives"),
    ("C5 the block counter does not advance", "CH2", CHACHA, "            counter &+= 1\n", "", "primitives"),
    ("C6 a wrong constant word", "CH1", CHACHA, "0x6b20_6574]", "0x6b20_6575]", "primitives"),
    ("C7 the initial state is not added at the end", "CH1", CHACHA, "let word = state[index] &+ initial[index]", "let word = state[index]", "primitives"),
    ("C8 a diagonal round uses a column", "CH1", CHACHA, "quarterRound(&state, 3, 4, 9, 14)", "quarterRound(&state, 3, 7, 11, 15)", "primitives"),
    ("C9 nine double rounds instead of ten", "CH1", CHACHA, "for _ in 0..<10 {", "for _ in 0..<9 {", "primitives"),
    ("C10 NIP-44 starts the key stream at block 1", "N5", CHACHA, "initialCounter: UInt32 = 0, _ input", "initialCounter: UInt32 = 1, _ input", "nip44"),
    # ---- HMAC, HKDF
    ("H1 HKDF-expand does not chain the previous block", "HK7", DIGEST, "previous + info + [index]", "info + [index]", "primitives"),
    ("H2 HKDF-extract swaps salt and key", "HK6", DIGEST, "hmacSHA256(key: salt, inputKey)", "hmacSHA256(key: inputKey, salt)", "primitives"),
    ("H3 the MAC comparison accepts everything", "HK4", DIGEST,
     "        HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: message, using: SymmetricKey(data: key))", "        !key.isEmpty", "primitives"),
    # ---- keys, BIP-340
    ("K1 signature verification accepts everything", "BS3", KEYS, "        return key.isValid(parsed, for: message)", "        return parsed.dataRepresentation.count == 64", "bip340"),
    ("K2 signing ignores the auxiliary randomness", "BS2", KEYS, "auxiliaryRand: auxiliary)", "auxiliaryRand: [UInt8](repeating: 0, count: 32))", "bip340"),
    ("K3 a public key is not checked to be on the curve", "BK5", KEYS, "            _ = try P256K.Schnorr.XonlyKey(dataRepresentation: coordinate)", "            _ = try LinkPublicKeyUnchecked(coordinate)", "bip340"),
    ("K4 upper-case hex is accepted on the wire", "BY3", BYTES, "decode(text, upperCaseToo: false)", "decode(text, upperCaseToo: true)", "primitives"),
    ("K5 a secret key prints its scalar", "BK10", KEYS, 'var description: String { "LinkSecretKey(\\(publicKey.hex.prefix(8))…)" }', 'var description: String { "LinkSecretKey(\\(LinkHex.encode(scalar)))" }', "bip340"),
    ("K6 random integers are reduced without rejection (modulo bias)", "BY7", BYTES, "            if candidate < limit { return candidate % span }", "            if candidate <= UInt64.max || candidate < limit { return candidate % span }", "primitives"),
    # ---- NIP-44
    ("N1 another salt for the conversation key", "N1", NIP44, 'static let saltText = "nip44-v2"', 'static let saltText = "nip44-v3"', "nip44"),
    ("N2 the MAC key is taken from the wrong place", "N2", NIP44, "hmacKey: Array(keys[44..<76])", "hmacKey: Array(keys[32..<64])", "nip44"),
    ("N3 the padding buckets are twice as fine", "N3", NIP44, "nextPower <= 256 ? 32 : nextPower / 8", "nextPower <= 256 ? 32 : nextPower / 16", "nip44"),
    ("N4 the length prefix is little-endian", "N5", NIP44, "var padded: [UInt8] = LinkWire.bigEndian(UInt16(plaintext.count))", "var padded: [UInt8] = LinkWire.bigEndian(UInt16(plaintext.count)).reversed()", "nip44"),
    ("N5 the MAC does not cover the nonce when encrypting", "N5", NIP44, "let mac = LinkDigest.hmacSHA256(key: keys.hmacKey, nonce + ciphertext)", "let mac = LinkDigest.hmacSHA256(key: keys.hmacKey, ciphertext)", "nip44"),
    ("N6 the MAC does not cover the nonce when decrypting", "N6", NIP44, "guard LinkDigest.hmacSHA256Matches(key: keys.hmacKey, nonce + ciphertext, mac: mac) else {", "guard LinkDigest.hmacSHA256Matches(key: keys.hmacKey, ciphertext, mac: mac) else {", "nip44"),
    ("N7 the MAC is not checked", "NS3", NIP44, "guard LinkDigest.hmacSHA256Matches(key: keys.hmacKey, nonce + ciphertext, mac: mac) else {", "guard mac.count == 32 else {", "nip44"),
    ("N8 any version byte is accepted", "NS6", NIP44, "        guard data[0] == version else { throw Failure.unknownVersion }\n", "", "nip44"),
    ("N9 the # marker is not recognised", "NS7", NIP44, "guard characters > 0, payload.utf8.first != 0x23 else", "guard characters > 0 else", "nip44"),
    ("N10 a payload longer than the original format is decoded", "NF6", NIP44, "guard characters >= minimumPayloadCharacters, characters <= maximumPayloadCharacters else {", "guard characters >= minimumPayloadCharacters else {", "nip44"),
    ("N11 the extended (6-byte) length prefix is accepted", "NF7", NIP44, "        guard length != 0 else { throw Failure.extendedLengthFormat }", "        guard length != 0 else { return Array(padded[6...]) }", "nip44"),
    ("N12 non-canonical base64 is accepted", "NS10", NIP44, "guard let decoded = Data(base64Encoded: payload), LinkText.same(decoded.base64EncodedString(), payload) else {", "guard let decoded = Data(base64Encoded: payload) else {", "nip44"),
    ("N13 a plaintext that is not UTF-8 is returned", "NS12", NIP44, "        guard Array(text.utf8) == plaintext else { throw Failure.invalidUTF8 }\n", "", "nip44"),
    ("N14 the largest plaintext is one byte smaller", "NF1", NIP44, "public static let maximumPlaintextBytes = 65_535", "public static let maximumPlaintextBytes = 65_534", "nip44"),
    ("N15 a one-byte plaintext is refused", "N5", NIP44, "public static let minimumPlaintextBytes = 1", "public static let minimumPlaintextBytes = 2", "nip44"),
    ("N16 the conversation key hashes the shared coordinate instead of extracting", "N1", NIP44, "LinkDigest.hkdfExtract(salt: Array(saltText.utf8), inputKey: shared)", "LinkDigest.sha256(shared)", "nip44"),
    ("N17 the nonce is constant", "NS14", NIP44, "try encrypt(plaintext, key: key, nonce: entropy.nextBytes(32))", "try encrypt(plaintext, key: key, nonce: [UInt8](repeating: 7, count: 32 + entropy.nextBytes(0).count))", "nip44"),
    ("N18 padding of the wrong length is accepted", "NF8", NIP44, "        guard padded.count == 2 + paddedLength(length) else { throw Failure.invalidPadding }", "        guard padded.count >= 2 + length else { throw Failure.invalidPadding }", "nip44"),
    # ---- JSON
    ("J1 a repeated member name is accepted", "J6", JSON_, "                guard names.insert(Array(name.utf8)).inserted else { throw Failure.duplicateName }", "                _ = names.insert(Array(name.utf8))", "json"),
    ("J2 a fraction is not refused as a number", "J6", JSON_, "            if position < bytes.count, [0x2e, 0x65, 0x45].contains(bytes[position]) { throw Failure.invalidNumber }\n", "", "json"),
    ("J3 no nesting limit", "J7", JSON_, "guard depth <= LinkJSON.maximumDepth else { throw Failure.tooDeep }", "guard depth <= 100_000 else { throw Failure.tooDeep }", "json"),
    ("J4 no size limit", "J8", JSON_, "        guard bytes.count <= maximumBytes else { throw Failure.tooLarge }\n", "", "json"),
    ("J5 control characters are written verbatim", "J1", JSON_, "                out.append(contentsOf: [0x5c, 0x75, 0x30, 0x30, hexDigits[Int(byte >> 4)], hexDigits[Int(byte & 0x0f)]])", "                out.append(byte)", "json"),
    ("J6 the slash is escaped (as Foundation does)", "J1", JSON_, "            default: out.append(byte)\n            }\n        }\n        out.append(0x22)", "            default:\n                if byte == 0x2f { out.append(0x5c) }\n                out.append(byte)\n            }\n        }\n        out.append(0x22)", "json"),
    ("J7 bytes that are not UTF-8 are repaired instead of refused", "J9", JSON_, "        guard Array(String(decoding: bytes, as: UTF8.self).utf8) == bytes else { throw Failure.invalidUTF8 }\n", "", "json"),
    ("J8 text after the value is ignored", "J6", JSON_, "        guard parser.position == bytes.count else { throw Failure.trailingCharacters }\n", "", "json"),
    ("J9 a leading zero is accepted", "J6", JSON_, "            if digits > 1, bytes[digitsStart] == 0x30 { throw Failure.invalidNumber }\n", "", "json"),
    ("J10 member names are compared after Unicode normalization", "TX3", JSON_, "guard names.insert(Array(name.utf8)).inserted else", "guard names.insert(Array(name.precomposedStringWithCanonicalMapping.utf8)).inserted else", "primitives"),
    ("T1 protocol text is compared the way Swift compares strings", "TX1", BYTES, "        one.utf8.elementsEqual(other.utf8)", "        one == other", "primitives"),
    # ---- events
    ("E1 the id preimage does not start with 0", "EV1", EVENT, "            .integer(0), .string(pubkey),", "            .integer(1), .string(pubkey),", "events"),
    ("E2 verify() does not check the signature", "EV12", EVENT, "              signer.verifies(signature: signature, message: idBytes) else { throw NostrFailure.invalidSignature }", "              idBytes.count == 32, signature.count == 64, signer.hex.count == 64 else { throw NostrFailure.invalidSignature }", "events"),
    ("E3 verify() does not check the id", "EV7", EVENT, "        guard LinkText.same(body.computedID(), id) else { throw NostrFailure.idMismatch }\n", "", "events"),
    ("E4 an event may carry extra members", "EP3", EVENT, "        for member in members where !LinkText.list(NostrEvent.memberNames, has: member.name) {\n            throw NostrFailure.unexpected(member.name)\n        }\n", "", "events"),
    ("E5 a rumor may carry a signature", "ER3", EVENT, '    static let memberNames = ["id", "pubkey", "created_at", "kind", "tags", "content"]', '    static let memberNames = ["id", "pubkey", "created_at", "kind", "tags", "content", "sig"]', "events"),
    ("E6 a rumor's id is not checked", "ER4", EVENT, "        guard LinkText.same(body.computedID(), idText) else { throw NostrFailure.idMismatch }\n", "", "events"),
    ("E7 an empty tag is accepted", "EV17", EVENT, '        guard tags.allSatisfy({ !$0.isEmpty }) else { throw NostrFailure.shape("tags") }\n', "", "events"),
    ("E8 the signature is made over something else than the id", "EV4", EVENT, "let signature = try secret.signature(over: id, auxiliary: entropy.nextBytes(32))", "let signature = try secret.signature(over: LinkDigest.sha256(id), auxiliary: entropy.nextBytes(32))", "events"),
    # ---- AUTH, deletion, expiration
    ("A1 the challenge is not compared", "AU4", RELAY, "        guard LinkText.same(claimedChallenge, challenge) else { throw Failure.challengeMismatch }\n", "        _ = claimedChallenge\n", "events"),
    ("A2 the relay address is not compared", "AU5", RELAY, "let theirs = canonicalRelay(claimedRelay), LinkText.same(mine, theirs) else {", "let theirs = canonicalRelay(claimedRelay), !mine.isEmpty, !theirs.isEmpty else {", "events"),
    ("A3 an old AUTH response is accepted", "AU7", RELAY, "        guard !overflow, difference.magnitude <= UInt64(toleranceSeconds) else { throw Failure.stale }\n", "        _ = (difference, overflow)\n", "events"),
    ("A4 any kind is accepted as an AUTH response", "AU10", RELAY, "        guard event.kind == kind else { throw Failure.wrongKind }\n        let signer: LinkPublicKey", "        let signer: LinkPublicKey", "events"),
    ("A5 the AUTH response is not verified", "AU12", RELAY, "            signer = try event.verify()\n        } catch let failure as NostrFailure {\n            throw Failure.invalid(failure)", "            signer = try LinkPublicKey(hex: event.pubkey)\n        } catch let failure as NostrFailure {\n            throw Failure.invalid(failure)", "events"),
    ("A6 the AUTH response has another kind", "AU1", RELAY, "public static let kind = 22242", "public static let kind = 22243", "events"),
    ("A8 a port above 65,535 is accepted", "AU16", RELAY, "value >= 1, value <= 65_535 else { return nil }", "value >= 1 else { return nil }", "events"),
    # (The parser is an initializer since stage S4; the replacement written for the function it was did not compile.)
    ("A9 a port that cannot be read is taken for the default port", "AU16", RELAY,
     "            guard !portText.isEmpty, portText.count <= 5, portText.allSatisfy(isDigit),\n                  let value = Int(String(decoding: portText, as: UTF8.self)), value >= 1, value <= 65_535 else { return nil }\n            port = value",
     "            if !portText.isEmpty, portText.count <= 5, portText.allSatisfy(isDigit),\n               let value = Int(String(decoding: portText, as: UTF8.self)), value >= 1, value <= 65_535 { port = value }", "events"),
    ("A10 a second challenge tag is passed over", "AU17", RELAY, "            case .malformed: throw Failure.malformedTag(name)\n            }\n        }\n        let claimedChallenge", "            case .malformed: return event.tagValues(name).first ?? \"\"\n            }\n        }\n        let claimedChallenge", "events"),
    ("A11 the host's characters are not checked (user information is accepted)", "AU15", RELAY, "              host.allSatisfy({ isDigit($0) || isLetter($0) || $0 == 0x2d || $0 == 0x2e }) else { return nil }", "              host.allSatisfy({ $0 != 0x2e || $0 == 0x2e }) else { return nil }", "events"),
    ("A12 a percent sign need not start an escape", "AU16", RELAY, "guard index + 2 < tail.count, isHexDigit(tail[index + 1]), isHexDigit(tail[index + 2]) else { return nil }", "guard index + 2 < tail.count else { return nil }", "events"),
    ("A13 any printable character is accepted in the path", "AU16", RELAY, "guard isDigit(byte) || isLetter(byte) || allowed.contains(byte) else { return nil }", "guard byte > 0x20, byte < 0x7f, byte != 0x23 else { return nil }", "events"),
    ("A14 empty host labels are accepted", "AU16", RELAY, "guard !label.isEmpty, label.count <= 63, label.first != 0x2d, label.last != 0x2d else { return nil }", "guard label.count <= 63, label.first != 0x2d, label.last != 0x2d else { return nil }", "events"),
    ("A7 the port is not part of the relay's identity", "AU6", RELAY, 'host.map(lowered) + Array(":\\(port)".utf8) + tail', 'host.map(lowered) + Array(":\\(port - port)".utf8) + tail', "events"),
    ("D1 the deletion request has no k tag", "DL1", RELAY, 'let tags = eventIDs.map { ["e", $0] } + [["k", String(deletedKind)]]', 'let tags = eventIDs.map { ["e", $0] } + (deletedKind < 0 ? [["k", ""]] : [])', "events"),
    ("X1 a malformed expiration is read as none", "XR4", WRAP, "              let value = Int64(text) else { throw GiftWrap.Failure.malformedExpiration }\n        return value", "              let value = Int64(text) else { return nil }\n        return value", "events"),
    ("X2 a wrap is still accepted at its expiration", "GR2", WRAP, "if let expiresAt, expiresAt <= now { throw Failure.expired }", "if let expiresAt, expiresAt < now { throw Failure.expired }", "giftwrap"),
    ("X3 the expiration is ignored", "GR3", WRAP, "        if let expiresAt, expiresAt <= now { throw Failure.expired }\n", "", "giftwrap"),
    ("X4 a stored wrap carries no expiration", "GW2", WRAP, "        if delivery == .durable { tags.append(Expiration.tag(at: now + LinkLimits.durableLifetimeSeconds)) }\n", "", "giftwrap"),
    ("X5 a stored wrap lives 70 days", "GW2", WRAP, "durableLifetimeSeconds: Int64 = 7 * 24 * 3600", "durableLifetimeSeconds: Int64 = 70 * 24 * 3600", "giftwrap"),
    # ---- gift wrap
    ("G1 the wrap is signed by the author's key, not a one-time key", "GW5", WRAP, "let oneTime = LinkSecretKey.generate(entropy: &entropy)", "let oneTime = entropy.nextBytes(0).isEmpty ? author : author", "giftwrap"),
    ("G2 the seal names the recipient in a tag", "GW7", WRAP, "kind: sealKind, tags: [], content: content, createdAt: createdAt, secret: author, entropy: &entropy)", 'kind: sealKind, tags: [["p", recipient.hex]], content: content, createdAt: createdAt, secret: author, entropy: &entropy)', "giftwrap"),
    ("G3 dates are moved into the future", "GT1", WRAP, "        return max(0, now - jitter)", "        return max(0, now + jitter)", "giftwrap"),
    ("G4 dates are not randomized", "GT2", WRAP, "        return max(0, now - jitter)", "        return max(0, now - jitter + jitter)", "giftwrap"),
    ("G5 dates are moved up to two days", "GT1", WRAP, "timestampJitterSeconds: UInt64 = 600", "timestampJitterSeconds: UInt64 = 172_800", "giftwrap"),
    ("G6 the p tag is not checked on arrival", "GR4", WRAP, "        guard addressees.count == 1, addressees[0].count >= 2,\n              LinkText.same(addressees[0][1], recipient.publicKey.hex) else {", "        guard addressees.count >= 0 else {", "giftwrap"),
    ("G7 the wrap's signature is not verified before decryption", "GR10", WRAP, "            oneTime = try wrap.verify()", "            oneTime = try LinkPublicKey(hex: wrap.pubkey)", "giftwrap"),
    ("G8 a seal of any kind is accepted", "GS2", WRAP, "        guard seal.kind == sealKind else { throw Failure.sealKind }\n", "", "giftwrap"),
    ("G9 a seal with tags is accepted", "GS3", WRAP, "        guard seal.tags.isEmpty else { throw Failure.sealHasTags }\n", "", "giftwrap"),
    ("G10 the seal's signature is not verified", "GS4", WRAP, "            signer = try seal.verify()", "            signer = try LinkPublicKey(hex: seal.pubkey)", "giftwrap"),
    ("G11 the caller's signer gate is not consulted", "GS6", WRAP, "        guard acceptSigner(signer) else { throw Failure.signerNotAccepted }\n", "", "giftwrap"),
    ("G12 the signer gate is consulted only after the seal's content was decrypted", "GS8", WRAP, GATE_THEN_RUMOR, RUMOR_THEN_GATE, "giftwrap"),
    ("G13 the rumor's author is not compared with the seal's signer", "GU1", WRAP, "        guard LinkText.same(rumor.pubkey, signer.hex) else { throw Failure.rumorNotBySealSigner }\n", "", "giftwrap"),
    ("G14 an oversized wrap is accepted on arrival", "LM9", WRAP, "        guard wrap.encodedByteCount <= LinkLimits.wrapBytes else { throw Failure.wrapTooLarge }\n        let addressees", "        let addressees", "limits"),
    ("G15 an oversized wrap is produced", "LM3", WRAP, "        guard wrap.encodedByteCount <= LinkLimits.wrapBytes else { throw Failure.wrapTooLarge }\n        return wrap", "        return wrap", "limits"),
    ("G16 the rumor layer has no limit of its own", "LM5", WRAP, "        guard rumorText.utf8.count <= LinkLimits.layerPlaintextBytes else { throw Failure.rumorTooLarge }\n", "", "limits"),
    ("G17 the seal layer has no limit of its own", "LM4", WRAP, "        guard sealText.utf8.count <= LinkLimits.layerPlaintextBytes else { throw Failure.sealTooLarge }\n", "", "limits"),
    ("G18 stored and ephemeral kinds are swapped", "GW2", WRAP, "kind: delivery == .durable ? durableKind : ephemeralKind", "kind: delivery == .durable ? ephemeralKind : durableKind", "giftwrap"),
    ("G19 an event of any kind is opened as a gift wrap", "GR5", WRAP, "        guard wrap.kind == durableKind || wrap.kind == ephemeralKind else { throw Failure.notAGiftWrap }\n", "", "giftwrap"),
    ("G20 a rumor by someone else is sealed under the author's name", "GW11", WRAP, "        guard LinkText.same(rumor.pubkey, author.publicKey.hex) else { throw Failure.rumorAuthorMismatch }\n", "", "giftwrap"),
    ("G24 a wrap one byte over the limit is accepted on arrival", "LM13", WRAP, "        guard wrap.encodedByteCount <= LinkLimits.wrapBytes else { throw Failure.wrapTooLarge }\n        let addressees", "        guard wrap.encodedByteCount <= LinkLimits.wrapBytes + 1 else { throw Failure.wrapTooLarge }\n        let addressees", "limits"),
    ("G25 the wrap limit is 60,001 bytes", "LM12", WRAP, "public static let wrapBytes = 60_000", "public static let wrapBytes = 60_001", "limits"),
    ("G21 the wrap limit is 600,000 bytes", "LM3", WRAP, "public static let wrapBytes = 60_000", "public static let wrapBytes = 600_000", "limits"),
    ("G22 the clock bound leaves no room for the expiration", "GT6", WRAP, "guard now >= 0, now <= EventBody.maximumTimestamp - LinkLimits.durableLifetimeSeconds else { throw Failure.clock }", "guard now >= 0, now <= EventBody.maximumTimestamp else { throw Failure.clock }", "giftwrap"),
    ("G23 a negative clock is accepted", "GT6", WRAP, "guard now >= 0, now <= EventBody.maximumTimestamp - LinkLimits.durableLifetimeSeconds else { throw Failure.clock }", "guard now >= -1, now <= EventBody.maximumTimestamp - LinkLimits.durableLifetimeSeconds else { throw Failure.clock }", "giftwrap"),
    # ---- NIP-17 rumors
    ("M1 a chat rumor for someone else is read", "DM3", DM, "        guard rumor.kind == chatKind else { throw Failure.wrongKind }\n        try requireRecipient(rumor, recipient)\n", "        guard rumor.kind == chatKind else { throw Failure.wrongKind }\n", "messages"),
    ("M2 any file encryption algorithm is accepted", "DF4", DM, '        guard LinkText.same(try single("encryption-algorithm"), fileEncryption) else {', '        guard !(try single("encryption-algorithm")).isEmpty else {', "messages"),
    ("M3 reserved tags can be added again", "DM4", DM, "            if LinkText.list(reserved, has: name) { throw Failure.reservedTag(name) }\n", "            _ = name\n", "messages"),
    ("M4 the file key's shape is not checked", "DF4", DM, '            guard LinkHex.isLowerHex(keyHex, count: 64) else { throw Failure.fileTag("decryption-key") }\n', "", "messages"),
    ("M5 a rumor of another kind is read as a chat message", "DM6", DM, "        guard rumor.kind == chatKind else { throw Failure.wrongKind }\n", "", "messages"),
    ("M6 a rumor of another kind is read as a file message", "DF10", DM, "        guard rumor.kind == fileKind else { throw Failure.wrongKind }\n", "", "messages"),
    ("M7 800 fallback addresses are allowed", "DF11", DM, "static let maximumFallbacks = 8", "static let maximumFallbacks = 800", "messages"),
    ("M8 a valueless tag of a known name is skipped (required tags)", "DF12", DM,
     "            guard case .one(let value) = LinkText.singleValue(rumor.tags, named: name) else { throw Failure.fileTag(name) }\n            return value",
     "            guard let value = rumor.tagValues(name).first, rumor.tagValues(name).count == 1 else { throw Failure.fileTag(name) }\n            return value", "messages"),
    ("M9 a valueless fallback tag is skipped", "DF12", DM,
     'guard let fallbacks = LinkText.allValues(rumor.tags, named: "fallback") else { throw Failure.fileTag("fallback") }',
     'let fallbacks = rumor.tagValues("fallback")', "messages"),
    ("M10 file descriptions are compared the way Swift compares strings", "DF13", DM, "LinkText.same(one.url, other.url) && LinkText.same(one.mimeType, other.mimeType)", "one.url == other.url && LinkText.same(one.mimeType, other.mimeType)", "messages"),
    ("M11 the builder accepts a size the reader refuses", "DF14", DM, "if let encryptedSize, encryptedSize < 0 || encryptedSize > DirectMessage.maximumFileSize {", "if let encryptedSize, encryptedSize < 0 {", "messages"),
    ("M12 a second optional tag without a value is skipped", "DF12", BYTES, "        guard found.count == 1, found[0].count >= 2 else { return .malformed }\n        return .one(found[0][1])", "        guard let first = found.first(where: { $0.count >= 2 }) else { return .malformed }\n        return .one(first[1])", "messages"),
    # ---- vector files and pins
    ("V1 one changed character in the official NIP-44 vectors (pins)", "PIN nip44.vectors.json", VEC + "nip44.vectors.json", '"plaintext": "a",', '"plaintext": "b",', "pins"),
    ("V2 one changed character in the official NIP-44 vectors (the group refuses the file)", "N0 vector file nip44.vectors.json", VEC + "nip44.vectors.json", '"plaintext": "a",', '"plaintext": "b",', "nip44"),
    ("V3 a changed BIP-340 vector file is not used", "BS0 vector file bip340-test-vectors.csv", VEC + "bip340-test-vectors.csv", "index,secret key", "Index,secret key", "bip340"),
    ("V4 a changed cross-implementation fixture is not used", "XP0 vector file cross-python.json", VEC + "cross-python.json", '"name": "one byte"', '"name": "one  byte"', "cross"),
    ("V5 a changed pin", "PIN nip-examples.json", PINS, "fc4d22381ca8358d", "fc4d22381ca8358e", "pins"),
    ("V6 a changed RFC 8439 vector file is not used", "CH0 vector file rfc8439-chacha20.json", VEC + "rfc8439-chacha20.json", '"name": "2.3.2"', '"name": "2.3.3"', "primitives"),
    ("V8 a changed Swift-made fixture is not used", "XS0 vector file cross-swift.json", VEC + "cross-swift.json", '"madeBy": "briglia', '"madeBy":  "briglia', "cross"),
    ("V9 a file nobody pinned is put into the vector directory", "PIN the vector directory holds the pinned files and no other visible file", VEC + "extra.json", None, '{"sec": "0000000000000000000000000000000000000000000000000000000000000001"}\n', "pins"),
    ("V10 the vector directory cannot be listed (its files stay readable)", "PIN the vector directory can be listed", VEC, CHMOD, "0111", "pins"),
    ("V7 a changed NIP example file is not used", "EX0 vector file nip-examples.json", VEC + "nip-examples.json", "NIP-59 example wrap", "NIP-59 example  wrap", "examples"),
    # ================= Stage S3: the protocol =================
    # ---- relay frames and the session
    ("bRW1 the raw size of a frame is not checked before parsing", "RW8", RMSG, "        guard bytes.count <= maximumFrameBytes else { throw Failure.tooLarge }\n", "", "wire"),
    ("bRW2 an empty subscription id is accepted", "RW7", RMSG, "!text.isEmpty && text.utf8.count <= maximumSubscriptionBytes", "text.utf8.count <= maximumSubscriptionBytes", "wire"),
    ("bRW3 the event id of an OK is not checked", "RW7", RMSG, "guard let eventID = elements[1].stringValue, LinkHex.isLowerHex(eventID, count: 64) else {", "guard let eventID = elements[1].stringValue else {", "wire"),
    ("bRW4 a filter ignores its recipients", "RW12", RMSG, "            guard named.contains(where: { LinkText.list(recipients, has: $0) }) else { return false }\n", "            _ = named\n", "wire"),
    ("bRW5 the session publishes while the connection is down", "RW13", RCONN, "guard up, kept < RelaySession.maximumAwaiting else { return [] }", "guard kept < RelaySession.maximumAwaiting else { return [] }", "wire"),
    ("bRW6 an event on a foreign subscription is handed up", "RW20", RCONN, "            guard LinkText.same(name, subscription) else {\n                counters.refusedFrames += 1\n                return [.refused(.shape(\"subscription\"))]\n            }\n", "            _ = name\n", "wire"),
    ("bRW7 unanswered publishes are not bounded", "RW24", RCONN, "guard up, kept < RelaySession.maximumAwaiting else { return [] }", "guard up else { return [] }", "wire"),
    # Stage S4's corrections: giving an event up, and the bound on what waits for authentication.
    ("bRW11 an unanswered event that is given up stays", "RW32", RCONN, "        awaiting.removeAll { LinkText.same($0.id, eventID) }\n", "", "wire"),
    ("bRW12 a late answer to an event that was given up is reported", "RW33", RCONN, "        awaiting.removeAll { LinkText.same($0.id, eventID) }\n", "", "wire"),
    ("bRW13 an event that waits for authentication and is given up is transmitted all the same", "RW34", RCONN, "        afterAuth.removeAll { LinkText.same($0.id, eventID) }\n", "", "wire"),
    ("bRW14 events that wait for authentication do not count toward the bound", "RW35", RCONN, "guard up, kept < RelaySession.maximumAwaiting else { return [] }", "guard up, awaiting.count < RelaySession.maximumAwaiting else { return [] }", "wire"),
    ("bRW15 an OK with a value after its message is refused", "RW37", RMSG, "guard elements.count >= 4 else", "guard elements.count == 4 else", "wire"),
    ("bRW16 an EOSE with hints is refused", "RW37", RMSG, "guard elements.count == 2 || (elements.count > 2 && elements[2].arrayValue != nil) else", "guard elements.count == 2 else", "wire"),
    ("bRW17 a CLOSED with a value after its message is refused", "RW37", RMSG, "guard elements.count >= 3 else", "guard elements.count == 3 else", "wire"),
    ("bRW18 any third element is taken on an EOSE", "RW7", RMSG, "guard elements.count == 2 || (elements.count > 2 && elements[2].arrayValue != nil) else", "guard elements.count >= 2 else", "wire"),
    ("bRW8 a second challenge is signed while the first is unanswered", "RW29", RCONN, "guard let challenge, authEventID == nil,", "guard let challenge,", "wire"),
    ("bRW9 a publish refused for authentication is dropped", "RW30", RCONN, "            afterAuth.append(event)\n", "", "wire"),
    ("bRW10 the label of a frame is compared without regard to case", "RW7", RMSG, "        let label = elements[0].stringValue ?? \"\"\n        if LinkText.same(label, \"EVENT\") {\n            guard elements.count == 3", "        let label = (elements[0].stringValue ?? \"\").uppercased()\n        if LinkText.same(label, \"EVENT\") {\n            guard elements.count == 3", "wire"),
    # ---- envelope
    ("bEN1 any protocol version is accepted", "EN13", ENV, "guard let version = try single(\"bl\"), LinkText.same(version[1], LinkEnvelope.version) else { throw Failure.version }", "guard try single(\"bl\") != nil else { throw Failure.version }", "envelope"),
    ("bEN2 an unknown tag is passed over", "EN13", ENV, "            throw Failure.unknownTag\n", "", "envelope"),
    ("bEN3 a repeated tag is accepted", "EN13", ENV, "guard found.count == 1, found[0].count == elements else { throw Failure.tag(name) }", "guard found[0].count == elements else { throw Failure.tag(name) }", "envelope"),
    ("bEN4 a control rumor need not name its recipient", "EN16", ENV, "        guard case .one(let addressee) = LinkText.singleValue(rumor.tags, named: \"p\"),\n              LinkText.same(addressee, recipient.hex) else { throw Failure.recipientMismatch }\n", "", "envelope"),
    ("bEN5 a number without an item id is accepted", "EN17", ENV, "        if self.number != nil, messageID == nil { throw Failure.missing(\"mid\") }\n", "", "envelope"),
    ("bEN6 a part outside the numbered stream is accepted", "EN17", ENV, "        if part != nil, self.number == nil || !(rumor.kind == DirectMessage.chatKind || (isFile && inline)) {\n            throw Failure.misplaced(\"part\")\n        }\n", "", "envelope"),
    ("bEN7 a numbered request may travel under another id", "EN17", ENV, "            if let messageID, message.requestClass != nil, let requestID = message.requestID, !LinkText.same(messageID, requestID) {\n                throw Failure.misplaced(\"mid\")\n            }\n", "", "envelope"),
    ("bEN8 a number with a leading zero is accepted", "EN18", BYTES, "        if digits.count > 1, digits[0] == 0x30 { return nil }\n", "", "envelope"),
    ("bEN9 base64url that is not canonical is accepted", "EN20", BYTES, "        guard LinkText.same(encode(out), text) else { return nil }\n", "", "envelope"),
    ("bEN10 a part's group need not be its item id", "EN17", ENV, "            guard LinkText.same(messageID, tag[2]) else { throw Failure.tag(\"part\") }\n", "", "envelope"),
    ("bEN11 a role on a control message is accepted", "EN17", ENV, "        if rumor.kind == LinkEnvelope.controlKind, role != nil { throw Failure.misplaced(\"role\") }\n", "", "envelope"),
    ("bEN12 a time above 2^53-1 is accepted", "EN13", ENV, "            guard let value = LinkText.decimal(tag[1], low, LinkNumber.maximum) else { throw Failure.tag(name) }", "            guard let value = LinkText.decimal(tag[1], low, Int64.max) else { throw Failure.tag(name) }", "envelope"),
    # ---- control messages
    ("bCT1 a member the type does not define is passed over", "CT7", CSCHEMA, "        for member in members where !fields.contains(where: { LinkText.same($0.name, member.name) }) {\n            throw ControlFailure.unexpectedField\n        }\n", "", "control"),
    ("bCT2 a missing required field is accepted", "CT7", CSCHEMA, "                if field.required { throw ControlFailure.missing(field.name) }\n", "", "control"),
    ("bCT3 a word outside a choice is accepted", "CT7", CSCHEMA, "            return LinkText.list(words, has: text)\n", "            return !words.isEmpty && !text.isEmpty\n", "control"),
    ("bCT4 the size of a control message is not checked before parsing", "CT8", CSCHEMA, "        guard content.utf8.count <= ControlMessage.maximumBytes else { throw ControlFailure.tooLarge }\n        let value: LinkJSON", "        let value: LinkJSON", "control"),
    ("bCT5 the rules across the fields of an ack are not checked", "CT10", CTYPES, "            guard cumulative != answer else { throw ControlFailure.rule(\"ack shape\") }\n", "", "control"),
    ("bCT6 key_add may travel in the numbered stream", "CT14", CTYPES, "             (.keyAdd, .phone), (.keyReplace, .phone), (.serverCheck, .phone):\n            return .durable", "             (.keyAdd, .phone), (.keyReplace, .phone), (.serverCheck, .phone):\n            return .numbered", "control"),
    ("bCT7 a server_save with a key is numbered", "CT13", CTYPES, "            return message.has(\"key\") ? .durable : .numbered", "            return .numbered", "control"),
    ("bCT8 siwc finish is classified as an ordinary mutation", "CT13", CTYPES, "            if LinkText.same(message.text(\"action\"), \"finish\") { return .secretMutation }\n", "", "control"),
    ("bCT9 the summary of a message shows its values", "CT16", CSCHEMA, "type.rawValue + \"{\" + fields.map { $0.name }.joined(separator: \",\") + \"}\"", "type.rawValue + \"{\" + fields.map { $0.name + \"=\" + $0.value.encoded() }.joined(separator: \",\") + \"}\"", "control"),
    ("bCT10 a refusal names the sender's member", "CT17", CSCHEMA, "        for member in members where !fields.contains(where: { LinkText.same($0.name, member.name) }) {\n            throw ControlFailure.unexpectedField\n        }\n", "        for member in members where !fields.contains(where: { LinkText.same($0.name, member.name) }) {\n            throw ControlFailure.shape(member.name)\n        }\n", "control"),
    ("bCT11 reconciliation data is accepted in a hello that answers nothing", "CT10", CTYPES, "            guard data.isEmpty || (data.count == 6 && message.has(\"echo\")) else { throw ControlFailure.rule(\"hello data\") }\n", "", "control"),
    ("bCT12 the builder does not apply the reader's field rules", "CT9", CSCHEMA, "        self.fields = try type.checkedFields(fields)\n        try type.checkRules(self)\n        guard encoded()", "        self.fields = fields\n        try type.checkRules(self)\n        guard encoded()", "control"),
    ("bCT13 a text field has no size limit", "CT7", CSCHEMA, "            return text.utf8.count <= maximum\n", "            return maximum >= 0 && !text.utf8.isEmpty || text.utf8.isEmpty\n", "control"),
    # ---- chunking
    ("bCK1 a piece is taken to fit by its length, not by what was built", "CK5", CHUNK, "        var entropy = ScriptedEntropy(seed: \"briglia-link/measure\")\n", "        if content.utf8.count <= 24_000 { return true }\n        var entropy = ScriptedEntropy(seed: \"briglia-link/measure\")\n", "chunks"),
    ("bCK2 a text is cut inside a character", "CK12", CHUNK, "        for index in 1..<bytes.count where bytes[index] & 0xc0 != 0x80 { cuts.append(index) }", "        for index in 1..<bytes.count { cuts.append(index) }", "chunks"),
    ("bCK3 more than 64 parts are made", "CK8", CHUNK, "            guard pieces.count <= maximumParts else { throw Failure.tooLong }\n", "", "chunks"),
    ("bCK4 a text of more than a megabyte is split", "CK7", CHUNK, "        guard bytes.count <= maximumGroupBytes else { throw Failure.tooLong }\n", "", "chunks"),
    ("bCK5 a part out of order continues its group", "CK15", CHUNK, "guard isOpen, group == Array(part.group.utf8), count == part.count, part.index == numbers.count + 1,\n              let last = numbers.last else { return false }", "guard isOpen, group == Array(part.group.utf8), count == part.count,\n              let last = numbers.last else { return false }", "chunks"),
    ("bCK6 a part whose number does not follow continues its group", "CK16", CHUNK, "        return number == last + 1\n", "        return number > last\n", "chunks"),
    ("bCK7 a part of another group continues the open one", "CK17", CHUNK, "guard isOpen, group == Array(part.group.utf8), count == part.count, part.index == numbers.count + 1,", "guard isOpen, count == part.count, part.index == numbers.count + 1,", "chunks"),
    ("bCK8 a group has no size limit", "CK20", CHUNK, "        guard bytes <= LinkChunks.maximumGroupBytes else {\n            reset()\n            return .broken\n        }\n", "", "chunks"),
    ("bCK9 the piece is not the largest that fits", "CK4", CHUNK, "                if fits(piece(start, cuts[middle])) { low = middle } else { high = middle - 1 }", "                if fits(piece(start, cuts[middle])) { low = middle; high = middle } else { high = middle - 1 }", "chunks"),
    # ---- pairing
    ("bPA1 a pairing code in another spelling is accepted", "PA10", PAIR, "        guard LinkText.same(try self.payload(), payload) else { throw Failure.parameter(\"canonical\") }\n", "", "pairing"),
    ("bPA2 the secret is compared by its length only", "PA14", PAIR, "        return difference == 0 && candidate.count == PairingOffer.secretBytes ? .match : .wrong", "        return candidate.count == PairingOffer.secretBytes ? .match : .wrong", "pairing"),
    ("bPA3 the pairing secret never expires", "PA16", PAIR, "        guard now.seconds < expiresAt else { return .expired }\n", "", "pairing"),
    ("bPA4 a wrong try is not counted", "PA21", AOUT, "            next.pending?.attemptsLeft -= 1\n", "", "pairing"),
    ("bPA5 the pairing secret can be used again", "PA23", AOUT, "            guard next.devices.count < AssistantLink.maximumDevices else { return [.counted(.pairClosed)] }\n            next.pending = nil\n", "            guard next.devices.count < AssistantLink.maximumDevices else { return [.counted(.pairClosed)] }\n", "pairing"),
    ("bPA6 the gate admits any signer", "PA18", ALINK, "        pairings.index(of: key.hex) != nil || removal(of: key.hex, now: now) != nil\n            || (phase", "        true || pairings.index(of: key.hex) != nil || removal(of: key.hex, now: now) != nil\n            || (phase", "pairing"),
    ("bPA7 the secret itself is stored", "PA19", PAIR, "            digest: LinkHex.encode(LinkDigest.sha256(secret)), expiresAt:", "            digest: LinkHex.encode(secret + secret), expiresAt:", "pairing"),
    ("bPA8 a key that was unpaired can be paired again", "RE30", AOUT, "        guard !LinkText.list(pairings.retired, has: opened.signer.hex) else { return [.counted(.pairClosed)] }\n", "", "removal"),
    ("bPA9 a phone paired later is added to the entries written before", "PA30", AOUT, "            pairings = next\n            settleFiles()\n            sessions[opened.signer.hex] = Session(", "            for position in outbox.entries.indices {\n                outbox.entries[position].recipients.append(.init(key: opened.signer.hex, pairing: next.pairings, number: Int64(position + 1)))\n            }\n            pairings = next\n            settleFiles()\n            sessions[opened.signer.hex] = Session(", "pairing"),
    ("bPA10 a wrap from an unknown key is read for more than a pair_request", "PA20", AOUT, "        guard opened.stored, case .control(let message) = envelope.body, message.type == .pairRequest,\n              envelope.number == nil, envelope.messageID == nil, envelope.generation == nil,\n              let candidate", "        if case .chat = envelope.body { return [.process(InboundItem(device: opened.signer, kind: .chat(\"\"), itemID: \"x\", sentAt: now, receipts: [], carrierID: nil, requestClass: nil))] }\n        guard opened.stored, case .control(let message) = envelope.body, message.type == .pairRequest,\n              envelope.number == nil, envelope.messageID == nil, envelope.generation == nil,\n              let candidate", "pairing"),
    ("bPA11 the pairing code may exceed a QR code", "PA6", PAIR, "        guard text.utf8.count <= PairingOffer.maximumPayloadBytes else { throw Failure.tooLong }\n", "", "pairing"),
    # ---- the door
    ("bIN1 a wrap seen before is opened again", "IN2", INTAKE, "        guard !recentSet.contains(wrap.id) else { return .refused(.duplicate) }\n", "", "intake"),
    ("bIN2 unknown wraps are opened without limit", "IN6", INTAKE, "        guard unknownThisMinute < unknownPerMinute else {\n            unopenedTotal += 1\n            return .refused(.overBudget)\n        }\n", "", "intake"),
    ("bIN3 a stored wrap without an expiration is opened", "IN11", INTAKE, "            if stored, parcel.expiresAt == nil {", "            if stored, parcel.expiresAt == nil, parcel.wrapKind == 0 {", "intake"),
    ("bIN4 a refused wrap is not charged to the budget", "IN5", INTAKE, "        unknownThisMinute += 1\n        unknownTotal += 1\n", "", "intake"),
    ("bIN5 a wrap's id is remembered before the wrap is verified", "IN14", INTAKE, "        let refusal: Refusal\n        do {\n            let parcel", "        remember(wrap.id)\n        let refusal: Refusal\n        do {\n            let parcel", "intake"),
    # ---- outgoing streams
    ("bOG1 a restart does not take the counter from the outbox", "OG15", ALINK, "            if highest > pairings.devices[index].counter {\n                pairings.devices[index].counter = highest\n                changed.pairings = true\n            }\n", "            _ = highest\n", "outgoing"),
    ("bOG2 a counter that could not be saved is not kept in memory either", "OG13", AOUT, "        _ = save(.pairings, nextPairings.encoded())\n        pairings = nextPairings\n", "        if save(.pairings, nextPairings.encoded()) { pairings = nextPairings }\n", "outgoing"),
    ("bOG3 an acknowledgement beyond the counter is accepted", "OG20", AOUT, "        guard upto <= record.counter else { return [.counted(.ackBeyondCounter)] }\n", "", "outgoing"),
    ("bOG4 an acknowledgement counts for every phone", "OG21", AOUT, "        next.devices[index].acknowledged = upto\n        guard save(.pairings, next.encoded()) else { return [] }", "        for position in next.devices.indices { next.devices[position].acknowledged = min(upto, next.devices[position].counter) }\n        guard save(.pairings, next.encoded()) else { return [] }", "outgoing"),
    ("bOG5 an entry is removed when one of its phones has it", "OG27", ALINK, "            if pairings.devices.contains(where: { (entry.number(for: $0) ?? 0) > $0.settledThrough }) { return true }", "            if pairings.devices.allSatisfy({ (entry.number(for: $0) ?? Int64.max) > $0.settledThrough }) { return true }", "outgoing"),
    ("bOG6 the 30-day rule records no floor", "OG35", AOUT, "                next.devices[index].floor = max(next.devices[index].floor, number)\n", "", "outgoing"),
    ("bOG7 a wipe sets no cutoff", "OG17", AOUT, "        for index in next.devices.indices { next.devices[index].cutoff = next.devices[index].counter }\n", "", "outgoing"),
    ("bOG8 a wipe resets the counters", "OG17", AOUT, "        for index in next.devices.indices { next.devices[index].cutoff = next.devices[index].counter }\n", "        for index in next.devices.indices { next.devices[index].cutoff = 0; next.devices[index].counter = 0; next.devices[index].acknowledged = 0; next.devices[index].floor = 0 }\n", "outgoing"),
    ("bOG9 a file that cannot be read is taken for empty", "OG40", ALINK, "        case .unreadable: throw LinkRecord.Failure()", "        case .unreadable: return empty", "outgoing"),
    ("bOG10 a request's result goes to every phone", 'OG5', AIN, '            guard let posted = try? post(.control(reply), to: .only(item.device), now: now, entropy: &entropy) else {\n                // The reply could not be saved: the effect did happen, and\n                // the receipts say so', '            guard let posted = try? post(.control(reply), to: .everyDevice, now: now, entropy: &entropy) else {\n                // The reply could not be saved: the effect did happen, and\n                // the receipts say so', 'outgoing'),
    ("bOG11 an unacknowledged entry is transmitted again at every tick", "FR12", AOUT, "                if let last = lastTransmitted[slot], last.adding(seconds: AssistantLink.resendSeconds) > now { continue }\n", "", "relay"),
    ("bOG12 an entry is written with nobody to receive it", "OG1", AOUT, "        guard !keys.isEmpty else { return [] }\n", "", "outgoing"),
    ("bOG13 any control message can be put in the numbered stream", "OG7", AOUT, "        if case .control(let message) = body, message.transport(sentBy: .assistant) != .numbered { throw LinkFailure.transport }\n", "", "outgoing"),
    ("bOG14 an entry is not measured before it is written", "OG8", AOUT, "                guard LinkMeasure.fits(kind: envelope.kind, content: envelope.content, sharedTags: tags) else { throw LinkFailure.tooLarge }\n", "", "outgoing"),
    ("bOG15 a file of another version is read", "OG45", STORE, "        guard try record.whole(\"v\") == 1 else { throw Failure() }\n", "", "outgoing"),
    ("bOG16 a file with a member this build does not write is read", "OG43", STORE, "        guard let members = value.members, members.allSatisfy({ LinkText.list(names, has: $0.name) }) else { throw Failure() }", "        guard let members = value.members else { throw Failure() }", "outgoing"),
    ("bOG17 the ack tag is taken from whoever the dev tag names", "OG22", AIN, "        let device = opened.signer.hex\n        guard let index = pairings.index(of: device) else {\n", "        let device = pairings.devices.first { record in opened.envelope.originDevice.map { Array(record.key.utf8).starts(with: Array($0.utf8)) } ?? false }?.key ?? opened.signer.hex\n        guard let index = pairings.index(of: device) else {\n", "outgoing"),
    ("bOG18 the retention is ignored: entries are never dropped", "OG35", AOUT, "        for entry in outbox.entries where entry.at / 1000 + AssistantLink.retentionSeconds <= now.seconds {", "        for entry in outbox.entries where entry.at < 0 {", "outgoing"),
    # ---- incoming streams
    ('bIC1 an item is handed on although its receipt was not saved', 'IC4', AIN, '        guard save(.receipts, next.encoded()) else {\n            return answer(key, itemID: itemID, state: "not_saved", now: now)\n        }\n        receipts = next\n        // The number before it may be a part', '        _ = save(.receipts, next.encoded())\n        receipts = next\n        // The number before it may be a part', 'incoming'),
    ("bIC2 an item of another generation is taken into the current one", "IC56", AIN, "        guard generation == pairings.wipe else {\n            return answer(key, itemID: itemID, state: \"stale\", now: now) + [.counted(.staleGeneration)]\n        }\n", "", "incoming"),
    ("bIC3 the accepted number moves over an unsettled item", "IC32", STORE, "            guard case .settled = receipt.state else { break }\n            settled += 1", "            guard case .settled = receipt.state else { continue }\n            settled = Int(receipt.number - accepted)", "incoming"),
    ("bIC4 a resend of a settled item is handed on again", "IC35", AIN, "        case .settled(let outcome):\n            return settledAnswer(key, itemID: itemID, outcome, now: now)\n        case .started:", "        case .settled:\n            return handOn(opened, key: key, itemID: itemID, now: now)\n        case .started:", "incoming"),
    ('bIC5 a resend is looked up although its handler is alive', 'IC34', AIN, '            if live.contains(key) || pieces[key.device]?[key.number] != nil {\n                return answer(key, itemID: itemID, state: "in_progress", now: now)\n            }\n', '', 'incoming'),
    ("bIC6 a begun effect without a handler is run again", "IC44", AIN, "            // No handler is alive: it is not run again.\n            return settle([key], replyOutcome(device: key.device, requestID: itemID) ?? .uncertain, now: now)", "            return handOn(opened, key: key, itemID: itemID, now: now)", "incoming"),
    ("bIC7 a restart leaves a begun effect as it is", "IC41", ALINK, "            for index in next.devices[ledger].receipts.indices where next.devices[ledger].receipts[index].state == .started {", "            for index in next.devices[ledger].receipts.indices where next.devices[ledger].receipts[index].number < 0 {", "incoming"),
    ("bIC8 a carrier that is absent at a restart is taken for accepted", "IC29", ALINK, "            guard case .found(let outcome) = result, let ledger = next.index(of: key.device),", "            let outcome = ItemOutcome.message\n            guard result != .unreadable, let ledger = next.index(of: key.device),", "incoming"),
    ("bIC9 a store that cannot be read is taken for one without the carrier", "IC15", AIN, "        case .unreadable:\n            return answer(key, itemID: itemID, state: \"unresolved\", now: now)\n        case .absent:", "        case .unreadable, .absent:", "incoming"),
    ("bIC10 an unsettled receipt does not block removal", "IC10", ALINK, "            for receipt in ledger.receipts where receipt.state == .admitted && receipt.hasCarrier {\n                let id = LinkIdentity", "            for receipt in ledger.receipts where receipt.state == .admitted && receipt.hasCarrier && receipt.number < 0 {\n                let id = LinkIdentity", "incoming"),
    ("bIC11 before recovery the gate says nothing is blocked", "IC24", ALINK, "        guard phase == .ready else { return .unknown }", "        guard phase == .ready else { return .clear }", "incoming"),
    ('bIC12 the same number under another id is answered from the receipt', 'IC37', AIN, '        guard let itemID = opened.envelope.messageID, LinkText.same(itemID, receipt.itemID),\n              part?.index == receipt.part, part?.count == receipt.partCount else {', '        guard let itemID = opened.envelope.messageID,\n              part?.index == receipt.part, part?.count == receipt.partCount else {', 'incoming'),
    ("bIC13 an item ahead of a gap is admitted", "IC7", AIN, "        guard number == ledger.admitted + 1 else {", "        guard number >= ledger.admitted + 1 else {", "incoming"),
    ("bIC14 a request that carries a secret is admitted in the numbered stream", "IC47", AIN, "        if case .control(let message) = envelope.body, message.transport(sentBy: .phone) != .numbered {\n            return [.counted(.refusedShape)]\n        }\n", "", "incoming"),
    ("bIC15 a failed carrier save settles the item for good", "IC11", AIN, "        case .notSaved:\n            for key in item.receipts { live.remove(key) }\n            return answer(last, itemID: item.itemID, state: \"not_saved\", now: now)", "        case .notSaved:\n            return settle(item.receipts, .refused(code: \"storage\"), now: now)", "incoming"),
    ("bIC16 a wipe goes ahead while a handler is alive", "IC54", AOUT, "        guard live.isEmpty, liveRequests.isEmpty else { throw LinkFailure.busy }\n", "", "incoming"),
    ("bIC17 a wipe does not raise the generation", "IC55", AOUT, "        next.wipe += 1\n", "", "incoming"),
    ("bIC18 a saved reply is dropped while its receipt is unsettled", "IC45", ALINK, "            return begun.contains { pending in", "            return begun.isEmpty && begun.contains { pending in", "incoming"),
    ("bIC19 recovery is not needed before work starts", "IC26", AOUT, "    ) throws -> [AssistantEffect] {\n        guard phase == .ready else { throw LinkFailure.notReady }\n        let keys: [String]", "    ) throws -> [AssistantEffect] {\n        guard phase == .ready || phase == .recovering else { throw LinkFailure.notReady }\n        let keys: [String]", "incoming"),
    ("bIC20 a numbered item in an ephemeral wrap is admitted", "IC50", AIN, "        guard opened.stored, let generation = envelope.generation, let itemID = envelope.messageID else {", "        guard let generation = envelope.generation, let itemID = envelope.messageID else {", "incoming"),
    ("bIC21 the carrier id does not depend on the generation", "IC3", ALINK, "        let seed = Array(\"briglia-link/carrier/1\\n\\(device)\\n\\(generation)\\n\\(itemID)\".utf8)", "        let seed = Array(\"briglia-link/carrier/1\\n\\(device)\\n\\(generation * 0)\\n\\(itemID)\".utf8)", "incoming"),
    ('bIC22 a text that is an effect keeps its carrier flag', 'IC38', AIN, '            number: key.number, itemID: itemID, state: isEffect ? .started : .admitted, hasCarrier: !isEffect,\n            part: part?.index, partCount: part?.count))', '            number: key.number, itemID: itemID, state: .admitted, hasCarrier: true,\n            part: part?.index, partCount: part?.count))', 'incoming'),
    ('bIC23 the parts of a group are handed on one by one', 'IC62', AIN, '                guard let ledger = receipts.index(of: key.device), let last = numbers.last, receipts.devices[ledger].admitted >= last,\n                      held.count == numbers.count else {\n                    return answer(key, itemID: itemID, state: "in_progress", now: now)\n                }', '                guard let ledger = receipts.index(of: key.device), let last = numbers.last, receipts.devices[ledger].admitted >= last,\n                      held.count == numbers.count else {\n                    pieces[key.device]?[key.number] = nil\n                    live.insert(key)\n                    return [.process(item(.chat(text), [key.number], carrier: true))]\n                }', 'incoming'),
    ("bIC24 receipts ahead of the accepted number are not bounded", "IC67", AIN, "        guard ledger.receipts.count < AssistantLink.maximumOpenReceipts else {\n            // Too much is unsettled ahead of the accepted number: wait.\n            return answer(key, itemID: itemID, state: \"not_saved\", now: now)\n        }\n", "", "incoming"),
    ("bIC25 items that arrive ahead of a gap are not kept for when it closes", "IC8", AIN, "            if early[device, default: [:]].count < AssistantLink.maximumEarlyItems { early[device, default: [:]][number] = opened }\n", "", "incoming"),
    # ---- sessions
    ("bSE1 a phone shows entries before its session is reconciled", "SE2", PHONE, "    mutating func drain() -> [PhoneEffect] {\n        guard reconciled else { return [] }\n", "    mutating func drain() -> [PhoneEffect] {\n", "sessions"),
    ("bSE2 a phone takes any hello with data for the answer to its challenge", "SE11", PHONE, "        guard let echo = message.text(\"echo\"), let mine = challenge, LinkText.same(echo, mine),", "        guard let echo = message.text(\"echo\"), let mine = challenge, !echo.isEmpty, !mine.isEmpty,", "sessions"),
    ('bSE3 the assistant takes a sync whatever it echoes', 'SE14', AOUT, '        guard let challenge = sessions[device]?.challenge, LinkText.same(echo, challenge) else {', '        guard let challenge = sessions[device]?.challenge ?? sessions[device]?.used, !echo.isEmpty else {', 'sessions'),
    ('bSE4 a challenge can be answered twice', 'SE14', AOUT, '        sessions[device]?.challenge = nil\n        sessions[device]?.used = challenge\n', '        sessions[device]?.used = challenge\n', 'sessions'),
    ('bSE5 an older hello replaces a newer session', 'SE15', AOUT, '        if number > (current?.number ?? 0) {', '        if number > (current?.number ?? 0) || number > 0 {', 'sessions'),
    ("bSE6 a sync may claim more than was ever numbered", "SE21", AOUT, "        guard wipe == pairings.wipe, have <= pairings.devices[index].counter else { return [.counted(.staleReconcile)] }\n", "", "sessions"),
    ("bSE7 a wipe notice erases the phone's chat by itself", "SE27", PHONE, "                guard (message.number(\"gen\") ?? 0) > document.generation else { return [] }\n                return prompted(now: now, entropy: &entropy)", "                guard let generation = message.number(\"gen\"), generation > document.generation else { return [] }\n                var next = document\n                next.generation = generation\n                next.items = []\n                if let chat = next.assistant { next.duties.append(chat) }\n                _ = save(next)\n                return eraseEffects()", "sessions"),
    ('bSE8 a phone takes no notice of a wipe its session reports', 'SE24', PHONE, '        if wipe > next.generation {\n            // One commit:', '        if wipe > next.generation, wipe < 0 {\n            // One commit:', 'sessions'),
    ("bSE9 after a wipe the phone goes on with its old numbers", "IC59", PHONE, "            next.items = []\n            next.nextNumber = 1\n", "            next.items = []\n", "incoming"),
    ("bSE10 after a wipe the phone keeps what it had queued", "IC58", PHONE, "            next.items = []\n            next.nextNumber = 1\n", "            next.nextNumber = 1\n", "incoming"),
    ('bSE11 a phone that lost its connections keeps believing its session', 'SE24', PHONE, '    public mutating func linkDown() {\n        challenge = nil\n        reconciled = false\n', '    public mutating func linkDown() {\n        challenge = nil\n', 'sessions'),
    ("bSE12 every request for a session opens one at once", "SE8", PHONE, "        if let promptedAt, promptedAt.adding(seconds: PhoneLink.helloSpacingSeconds) > now {\n            promptDeferred = true\n            return []\n        }\n        promptedAt = now\n        return beginSession(now: now, entropy: &entropy)\n    }\n\n    func helloEffects", "        promptedAt = now\n        return beginSession(now: now, entropy: &entropy)\n    }\n\n    func helloEffects", "sessions"),
    ("bSE13 a phone ignores the numbers that no longer exist", "OG37", PHONE, "        if gone > next.have {\n            if floor > next.have, floor > cutoff { effects.append(.lost(through: floor)) }\n            next.have = gone\n        }\n", "", "outgoing"),
    ('bSE14 the assistant does not ask for a session when it starts', 'SE7', ALINK, '        phase = .ready\n        return pairings.devices.compactMap { device in', '        phase = .ready\n        return [] + pairings.devices.prefix(0).compactMap { device in', 'sessions'),
    ('bSE15 a phone uses an answer about its item before reconciliation', 'SE4', PHONE, '            guard reconciled else { return [.counted(.notReconciled)] }\n            if message.type == .reconcile {', '            if message.type == .reconcile {', 'sessions'),
    ('bSE16 a phone drops answered items although the hello names no such number', 'IC33', PHONE, '        let done = next.items.filter { $0.number <= accepted }\n        next.items.removeAll { $0.number <= accepted }\n        guard save(next) else { return [] }\n        answered = mine', '        let done = next.items.filter { $0.number <= accepted + 1 }\n        next.items.removeAll { $0.number <= accepted + 1 }\n        guard save(next) else { return [] }\n        answered = mine', 'incoming'),
    # ---- unnumbered traffic
    ("bUN1 a request that carries a secret is kept in the phone's outbox", "UN19", PHONE, "        if transport == .numbered {\n            guard let requestID = message.requestID else { throw LinkFailure.transport }", "        if transport == .numbered || message.requestClass == .secretMutation {\n            guard let requestID = message.requestID else { throw LinkFailure.transport }", "unnumbered"),
    ("bUN2 a resend of a recorded request is run again", "UN11", AIN, "        if let index = receipts.request(device, item.itemID) {\n            let record = receipts.requests[index]", "        if let index = receipts.request(device, item.itemID), item.itemID.isEmpty {\n            let record = receipts.requests[index]", "unnumbered"),
    ('bUN3 a record is dropped a day after it was made', 'UN15', AOUT, '            if case .settled = record.state { return record.deadline <= now.seconds }', '            if case .settled = record.state { return record.deadline - 6 * 24 * 3600 <= now.seconds }', 'unnumbered'),
    ("bUN4 request records are not bounded", "UN22", AIN, "        guard receipts.requests.filter({ LinkText.same($0.key, device) }).count < AssistantLink.maximumRequestRecords else {\n            return answer(device, itemID: item.itemID, generation: nil, number: nil, state: \"not_saved\", now: now)\n        }\n", "", "unnumbered"),
    ('bUN5 the same request id under another type is run', 'UN14', AIN, '            guard LinkText.same(record.type, type.rawValue), record.deadline == deadline else {', '            guard record.deadline == deadline else {', 'unnumbered'),
    ("bUN6 an ephemeral type is taken from a stored wrap", "UN4", AIN, "              (transport == .durable) == opened.stored else { return [.counted(.refusedShape)] }\n        // Only a mutation names", "              transport != .numbered else { return [.counted(.refusedShape)] }\n        // Only a mutation names", "unnumbered"),
    ("bUN7 the record of a request is made after it was handed on", "UN8", AIN, "        var next = receipts\n        next.requests.append(RequestRecord(", "        var next = receipts\n        if receipts.requests.isEmpty { liveRequests.insert(liveKey); return [.process(item)] }\n        next.requests.append(RequestRecord(", "unnumbered"),
    ("bUN8 the phone's waiting secret requests are not bounded", 'UN23', PHONE, '            guard pendingRequests.count < PhoneLink.maximumPendingRequests else { throw LinkFailure.busy }\n', '', 'unnumbered'),
    ("bUN9 a secret request of an earlier generation is run after a wipe", "UN24", AIN, "        guard opened.envelope.generation == pairings.wipe else {\n            return answer(device, itemID: requestID, generation: nil, number: nil, state: \"stale\", now: now) + [.counted(.staleGeneration)]\n        }\n", "", "unnumbered"),
    # ---- both ends through the relay
    ("bFR1 the phone never transmits an unanswered item again", "FR6", PHONE, "            attempts[item.number] = (count: attempt.count + 1, at: now)\n            if let effect = transmit(item) { effects.append(effect) }", "            attempts[item.number] = (count: attempt.count + 1, at: now)", "relay"),
    ("bFR2 a resent item is not answered again", "FR10", AIN, "        if number <= ledger.accepted {\n            // Inside the compacted prefix only the number is left.\n            return answer(key, itemID: itemID, state: \"accepted\", now: now)\n        }", "        if number <= ledger.accepted {\n            return []\n        }", "relay"),
    ("bFR3 the phone shows a number it has shown before", "FR21", PHONE, "        guard number > delivered else {\n            // Seen before: the acknowledgement is repeated.\n            return reconciled ? acknowledgement(now: now) + [.counted(.duplicate)] : [.counted(.duplicate)]\n        }\n", "        if number <= delivered { delivered = number - 1 }\n", "relay"),
    ('bFR4 the assistant does not transmit what a sync shows is missing', 'FR24', AOUT, '        return confirmation(to: device, now: now) + owed(to: device).map { entry in\n            lastTransmitted[entry.id + "/" + device] = now\n            return transmit(entry, to: device)\n        }.compactMap { $0 }', '        return confirmation(to: device, now: now)', 'relay'),
    ("bFR5 a resend is the same wrap again", "FR6", PHONE, "        let tags = item.tags + [[\"ack\", String(document.have)]]\n        guard let rumor", "        let tags = item.tags + [[\"ack\", String(document.have)]]\n        if (attempts[item.number]?.count ?? 0) >= 1 { return nil }\n        guard let rumor", "relay"),
    # ---- restart at every persistence point
    ("bRS1 a counter is saved before its entry (numbers can be skipped for ever)", "RS3", AOUT, "        guard save(.outbox, nextOutbox.encoded()) else { throw LinkFailure.storage(.outbox) }\n        outbox = nextOutbox", "        guard save(.pairings, nextPairings.encoded()), save(.outbox, nextOutbox.encoded()) else { throw LinkFailure.storage(.outbox) }\n        outbox = nextOutbox", "restart"),
    ("bRS2 the phone keeps its position in memory only", "RS4", PHONE, "        if let adopted { next.relays = adopted }\n        guard save(next) else { throw LinkFailure.storage(.app) }\n", "        if let adopted { next.relays = adopted }\n        document = next\n", "restart"),  # (S11: the anchor follows the relay adoption)
    ("bRS3 a carrier found at a restart does not settle its receipt", "IC28", ALINK, "            next.devices[ledger].receipts[index].state = .settled(outcome.sanitized)\n        }\n        for ledger in next.devices.indices { next.devices[ledger].advance() }\n        guard save(.receipts, next.encoded()) else {\n            phase = .paused(.receipts)", "            _ = outcome\n            next.devices[ledger].receipts[index].state = .admitted\n        }\n        for ledger in next.devices.indices { next.devices[ledger].advance() }\n        guard save(.receipts, next.encoded()) else {\n            phase = .paused(.receipts)", "incoming"),
    # ---- Stage S3, corrections of the first review: a lost message or a crash that stranded an end or ran something twice
    ('bLS1 the assistant does not answer the hello of its current session again', 'LS2', AOUT, '        } else if number == current?.number, LinkText.same(current?.theirs, theirs), let pending = current?.challenge {', '        } else if number < 0, number == current?.number, LinkText.same(current?.theirs, theirs), let pending = current?.challenge {', 'losses'),
    ('bLS2 a hello with the current number and another challenge is answered', 'LS1b', AOUT, '        } else if number == current?.number, LinkText.same(current?.theirs, theirs), let pending = current?.challenge {', '        } else if number == current?.number, let pending = current?.challenge {', 'losses'),
    ('bLS3 the hello of a reconciled session is answered again', 'LS3', AOUT, 'LinkText.same(current?.theirs, theirs), let pending = current?.challenge {', 'LinkText.same(current?.theirs, theirs), let pending = current?.challenge ?? current?.used {', 'losses'),
    ('bLS4 the phone transmits its sync once', 'LS5', PHONE, '        if reconciled, let pending = unconfirmed, pending.at.adding(', '        if reconciled, challenge != nil, let pending = unconfirmed, pending.at.adding(', 'losses'),
    ('bLS5 the assistant does not confirm a sync', 'LS5', AOUT, '        return confirmation(to: device, now: now) + owed(to: device).map { entry in', '        return owed(to: device).map { entry in', 'losses'),
    ("bLS6 any sync of the assistant confirms the phone's", 'LS7', PHONE, '        guard let echo = message.text("echo"), LinkText.same(echo, answered), message.number("wipe") == document.generation,', '        guard let echo = message.text("echo"), !echo.isEmpty, message.number("wipe") == document.generation,', 'losses'),
    ('bLS7 a sync that arrives again is not confirmed again', 'LS8', AOUT, '                return [.counted(.staleReconcile)] + confirmation(to: device, now: now)\n', '                return [.counted(.staleReconcile)]\n', 'losses'),
    ('bLS8 a phone that is heard without a session is not asked for one', 'LS10', AIN, '        return effects + nudgeIfAdrift(device, heard: live, now: now, entropy: &entropy)\n', '        return effects\n', 'losses'),  # (S11: the anchor follows `heard: live`)
    ('bLS9 the request for a session is not repeated as time passes', 'LS11b', AOUT, '            effects += nudgeIfAdrift(device.key, heard: false, now: now, entropy: &entropy)\n', '', 'losses'),
    ('bLS10 a phone that is off is asked for a session for ever', 'LS10b', AOUT, '            guard session.nudges < AssistantLink.maximumNudges else { return [] }\n', '', 'losses'),
    ('bLS11 a hello answered long ago still counts as a session being opened', 'LS10', AOUT, '        if session.challenge != nil, let answered = session.answeredAt, answered.adding(seconds: grace) > now { return [] }', '        if session.challenge != nil, grace > 0 { return [] }', 'losses'),
    ('bLS12 the duty to erase is not saved with the new generation', 'LS12', PHONE, '            if let chat = next.assistant, !LinkText.list(next.duties, has: chat) { next.duties.append(chat) }\n            guard save(next) else { return [] }\n            challenge = nil', '            guard save(next) else { return [] }\n            challenge = nil', 'losses'),
    ('bLS13 a session is opened while an erase is owed', 'LS15', PHONE, '        if phase != .idle, phase != .paused, !document.duties.isEmpty { return eraseEffects() }\n', '', 'losses'),
    ('bLS14 a text can be written while an erase is owed', 'LS16', PHONE, '        guard phase == .paired, document.duties.isEmpty else { throw LinkFailure.notReady }', '        guard phase == .paired else { throw LinkFailure.notReady }', 'losses'),
    ('bLS15 the erase counts as done although that could not be saved', 'LS17', PHONE, '        next.duties.removeAll { LinkText.same($0, chat.hex) }\n        guard save(next) else { return [] }\n', '        next.duties.removeAll { LinkText.same($0, chat.hex) }\n        if !save(next) { document = next }\n', 'losses'),
    ('bLS16 a copy of a request carries the time it is transmitted, not the time it was issued', 'LS20', PHONE, '            if let effect = transmission(pending.message, now: now, issuedAt: pending.issuedAt, acknowledging: true) {\n                effects.append(effect)', '            if let effect = transmission(pending.message, now: now, issuedAt: now, acknowledging: true) {\n                effects.append(effect)', 'losses'),
    ('bLS17 a request without a record is run after its deadline', 'LS25', AIN, '        guard deadline > receipts.droppedThrough(device, pairings.devices[paired].pairing), deadline > now.seconds,', '        guard deadline > receipts.droppedThrough(device, pairings.devices[paired].pairing),', 'losses'),
    ("bLS18 how far a phone's records were dropped is not saved", 'LS47', AOUT, '                nextReceipts.raiseMark(record.key, record.pairing, to: record.deadline)\n', '                _ = record\n', 'losses'),
    ("bLS19 how far a phone's records were dropped is not consulted", 'LS47', AIN, '        guard deadline > receipts.droppedThrough(device, pairings.devices[paired].pairing), deadline > now.seconds,', '        guard paired >= 0, deadline > now.seconds,', 'losses'),
    ('bLS20 a request dated far ahead is run', 'LS26', AIN, '              deadline - AssistantLink.requestLifetimeSeconds <= now.seconds + AssistantLink.requestLifetimeSeconds else {', '              deadline > 0 else {', 'losses'),
    ('bLS21 the id of a recorded request under another issue time is answered from the record', 'LS27', AIN, '            guard LinkText.same(record.type, type.rawValue), record.deadline == deadline else {', '            guard LinkText.same(record.type, type.rawValue) else {', 'losses'),
    ('bLS22 the phone repeats a request beyond its deadline', 'LS24', PHONE, '            guard pending.issuedAt.adding(seconds: AssistantLink.requestLifetimeSeconds) > now else {', '            guard pending.issuedAt.adding(seconds: AssistantLink.requestLifetimeSeconds) > now || now.seconds > 0 else {', 'losses'),
    ("bLS23 request records of an older generation survive the wipe's commit", 'LS30', ALINK, '        receipts.requests.removeAll { !paired($0.key, $0.pairing) || $0.generation < pairings.wipe }', '        receipts.requests.removeAll { !paired($0.key, $0.pairing) }', 'losses'),
    ('bLS24 a request record ahead of the wipe generation is read', 'LS32', ALINK, '              receipts.requests.allSatisfy({ $0.generation <= pairings.wipe }) else {', '              receipts.requests.allSatisfy({ $0.generation <= pairings.wipe || $0.generation > 0 }) else {', 'losses'),
    ('bLS25 two records for one request id are read', 'LS33', STORE, '            guard !requests[..<offset].contains(where: { LinkText.same($0.key, request.key) && LinkText.same($0.id, request.id) }) else {', '            guard !requests[..<offset].contains(where: { LinkText.same($0.key, request.key) && LinkText.same($0.id, request.id) && offset < 0 }) else {', 'losses'),
    ('bLS26 a later part is refused when the parts before it are not in memory', 'LS36', AIN, '        return other.state == .admitted && other.hasCarrier && LinkText.same(other.itemID, receipt.itemID)', '        return other.state == .admitted && (number == receipt.number || pieces[ledger.key]?[number] != nil) && other.hasCarrier && LinkText.same(other.itemID, receipt.itemID)', 'losses'),
    ("bLS27 a part's place in its group is not checked", 'LS39b', AIN, '            && other.part == offset + 1 && other.partCount == receipt.partCount', '            && other.partCount == receipt.partCount', 'losses'),
    ('bLS28 a number that comes back as another part of the same text is taken for the part that was admitted', 'LS39', AIN, '        guard let itemID = opened.envelope.messageID, LinkText.same(itemID, receipt.itemID),\n              part?.index == receipt.part, part?.count == receipt.partCount else {', '        guard let itemID = opened.envelope.messageID, LinkText.same(itemID, receipt.itemID),\n              part?.count == receipt.partCount else {', 'losses'),
    ("bLS29 the phone's full buffer drops the next entry in order", 'LS40', PHONE, '                guard number < farthest else { return drain() }\n                waiting[farthest] = nil\n', '                if farthest > 0 { return drain() }\n', 'losses'),
    ("bLS30 the phone's full buffer gives up the nearest entry, not the farthest", 'LS40', PHONE, '            if waiting.count >= PhoneLink.maximumWaiting, let farthest = waiting.keys.max() {\n                guard number < farthest else { return drain() }', '            if waiting.count >= PhoneLink.maximumWaiting, let farthest = waiting.keys.min() {\n                guard number < farthest else { return drain() }', 'losses'),
    ("bLS31 the phone's file may hold a number twice", 'LS42', PHONE, '                  zip(items, items.dropFirst()).allSatisfy({ $0.number < $1.number }),', '                  zip(items, items.dropFirst()).allSatisfy({ $0.number <= $1.number }),', 'losses'),
    ('bLS32 a stored item is not checked against what it would be transmitted as', 'LS43', PHONE, '                envelope.generation == generation, LinkText.same(envelope.messageID, itemID) else { throw LinkRecord.Failure() }', '                envelope.generation == generation else { throw LinkRecord.Failure() }', 'losses'),
    ("bLS33 the log may hold a number of a phone's stream twice", 'LS45a', STORE, '        guard Set(ids).count == ids.count, Set(slots).count == slots.count else { throw LinkRecord.Failure() }', '        guard Set(ids).count == ids.count else { throw LinkRecord.Failure() }', 'losses'),
    ('bLS34 an entry may name a phone twice', 'LS45b', STORE, '            guard !recipients[..<offset].contains(where: { LinkText.same($0.key, recipient.key) && $0.pairing == recipient.pairing }) else {', '            guard !recipients[..<offset].contains(where: { LinkText.same($0.key, recipient.key) && $0.pairing == recipient.pairing && offset < 0 }) else {', 'losses'),
    ('bLS35 two entries may have one id', 'LS45c', STORE, '        guard Set(ids).count == ids.count, Set(slots).count == slots.count else { throw LinkRecord.Failure() }', '        guard Set(slots).count == slots.count else { throw LinkRecord.Failure() }', 'losses'),
    ("bLS36 an entry's id may be any text", 'LS45d', STORE, '        guard LinkText.isToken(id, maximumBytes: OutboxEntry.maximumIDBytes) else { throw LinkRecord.Failure() }\n', '', 'losses'),
    ('bLS37 a key for OpenAI needs no model', 'CT10', CTYPES, '                guard message.has("model") else { throw ControlFailure.rule("key model") }\n', '', 'control'),
    ("bLS38 a sign-in 'use' need not say which login", 'CT10', CTYPES, '                guard exactly(["route", "client", "generation"]) else { throw ControlFailure.rule("siwc expect") }', '                guard present != nil else { throw ControlFailure.rule("siwc expect") }', 'control'),
    ("bLS39 a sign-in 'finish' need not say which attempt", 'CT10', CTYPES, '                guard exactly(["attempt"]) else { throw ControlFailure.rule("siwc expect") }', '                guard present != nil else { throw ControlFailure.rule("siwc expect") }', 'control'),
    ("bLS40 a sign-in 'start' may expect something", 'CT10', CTYPES, '                guard present == nil else { throw ControlFailure.rule("siwc expect") }', '                guard present == nil || present != nil else { throw ControlFailure.rule("siwc expect") }', 'control'),
    ("bLS41 the assistant's sync has no way to travel", 'CT11', CTYPES, '(.state, .assistant),\n             (.reconcile, .assistant):', '(.state, .assistant):', 'control'),
    ('bLS42 the mark is the clock at the dropping, not the latest deadline dropped', 'LS48', AOUT, '                nextReceipts.raiseMark(record.key, record.pairing, to: record.deadline)\n', '                nextReceipts.raiseMark(record.key, record.pairing, to: now.seconds + AssistantLink.requestLifetimeSeconds)\n', 'losses'),
    ('bLS43 two marks for one phone are read', 'LS49', STORE, '            guard !marks[..<offset].contains(where: { LinkText.same($0.key, mark.key) && $0.pairing == mark.pairing }) else {', '            guard !marks[..<offset].contains(where: { LinkText.same($0.key, mark.key) && $0.pairing == mark.pairing && offset < 0 }) else {', 'losses'),
    ('bLS44 a mark stays when its phone is unpaired', 'LS50', ALINK, '        receipts.marks.removeAll { !paired($0.key, $0.pairing) }\n', '', 'losses'),
    # ---- Stage S3, corrections of the second review
    ('bLS45 being unpaired drops an erase that was owed', 'LS55', PHONE, '        var next = Document()\n        next.duties = document.duties\n        if message.flag("erase") == true', '        var next = Document()\n        if message.flag("erase") == true', 'losses'),
    ("bLS46 'forget' ends the pairing without the duty to erase its chat", 'LS57', PHONE, '        if erase, let chat = document.assistant, !LinkText.list(next.duties, has: chat) { next.duties.append(chat) }\n', '', 'losses'),
    ('bLS47 a new pairing forgets an erase that was owed', 'LS59', PHONE, '        next.duties = document.duties\n        guard save(next) else { throw LinkFailure.storage(.app) }', '        guard save(next) else { throw LinkFailure.storage(.app) }', 'losses'),
    ('bLS48 the start does not say what erasing is owed', 'LS68', PHONE, '        return phase == .paused ? [] : eraseEffects()\n    }', '        return []\n    }', 'losses'),
    ("bLS49 the phone's file may name a chat to erase twice", 'LS61', PHONE, '            guard duties.count <= Document.maximumDuties, Set(duties.map { Array($0.utf8) }).count == duties.count else {', '            guard duties.count <= Document.maximumDuties else {', 'losses'),
    ('bLS50 a group is handed over only when its last part arrives last', 'LS53', AIN, '                      held.count == numbers.count else {', '                      held.count == numbers.count, last == key.number else {', 'losses'),
    ('bLS51 the texts of a group may be of any length together', 'LS54', AIN, '                guard held.reduce(0, { $0 + $1.utf8.count - 1 }) <= LinkChunks.maximumGroupBytes,', '                guard held.reduce(0, { $0 + $1.utf8.count - 1 }) <= Int.max,', 'losses'),
    ('bLS52 an item that does not continue the group before it leaves that group waiting', 'IC66', AIN, '        var effects = refuseBroken(around: ReceiptKey(device: key.device, generation: key.generation, number: key.number - 1), now: now)\n', '        var effects: [AssistantEffect] = []\n', 'incoming'),
    ("bLS53 a receipt may say 'part 3 of 2'", 'LS39g', STORE, '            guard index >= 1, count >= 2, index <= count, count <= Int64(LinkEnvelope.maximumParts) else { throw LinkRecord.Failure() }', '            guard index >= 1, count >= 2, count <= Int64(LinkEnvelope.maximumParts) else { throw LinkRecord.Failure() }', 'losses'),
    ('bLS54 receipts that a wipe drops are dropped after the outgoing log was looked at', 'LS62', ALINK, '        dropObsoleteReceipts()\n        // An entry stays', '        defer { dropObsoleteReceipts() }\n        // An entry stays', 'losses'),
    ('bLS55 a request record may be of any type', 'LS33b', STORE, 'let known = ControlType.named(type), ControlType.recorded.contains(known),', 'ControlType.named(type) != nil,', 'losses'),
    ('bLS56 a waiting item of the phone may be a request that never travels numbered', 'LS43b', PHONE, '                guard message.transport(sentBy: .phone) == .numbered else { throw LinkRecord.Failure() }', '                guard message.transport(sentBy: .phone) != nil else { throw LinkRecord.Failure() }', 'losses'),
    # ---- Stage S3, corrections of the third review
    ('bLS57 after a save that reports failure the phone goes on with what it had in memory', 'LS65', PHONE, '            start()\n            return false\n        }\n    }', '            return false\n        }\n    }', 'losses'),
    ('bLS58 a text in parts that becomes an effect has only its first receipt marked as begun', 'LS72', AIN, '        for key in item.receipts {\n            guard live.contains(key), LinkText.same(key.device, first.device)', '        for key in item.receipts.prefix(1) {\n            guard live.contains(key), LinkText.same(key.device, first.device)', 'losses'),
    ('bLS59 a receipt that became an effect still says it is a part', 'LS72', AIN, '            next.devices[ledger].receipts[index].part = nil\n            next.devices[ledger].receipts[index].partCount = nil\n', '', 'losses'),
    ('bLS60 a pairing is taken however many erases are owed', 'LS69', PHONE, '        guard document.duties.count < Document.maximumDuties else { throw LinkFailure.busy }\n', '', 'losses'),
    ("bLS61 the phone's file may name something that is not a key as a chat to erase", 'LS61b', PHONE, '                guard let key = value.stringValue, (try? LinkPublicKey(hex: key)) != nil else { throw LinkRecord.Failure() }\n                return key\n            }\n            guard duties.count', '                guard let key = value.stringValue else { throw LinkRecord.Failure() }\n                return key\n            }\n            guard duties.count', 'losses'),
    ('bLS62 the effect of a text in parts settles only its first receipt', 'LS71', AIN, '        return effects + settle(item.receipts, outcome, now: now)\n    }\n\n    /// Settles receipts with one outcome', '        return effects + settle(Array(item.receipts.prefix(1)), outcome, now: now)\n    }\n\n    /// Settles receipts with one outcome', 'losses'),
    # ---- Stage S3, correction of the fourth review
    ('bLS63 a phone that could not read its file saves over it', 'LS73', PHONE, '        guard phase != .idle, phase != .paused else { return false }\n        do {\n            try storage.save(.app, next.encoded())', '        do {\n            try storage.save(.app, next.encoded())', 'losses'),
    # ---- stage S6: a removal that asks the phone to erase its chat (group removal)
    ("bRE1 the farewell of Remove and erase says nothing of erasing", "RE4", AOUT,
     "        (try? ControlMessage(.unpaired, erase ? [.flag(\"erase\", true)] : [])).flatMap { transmission($0, to: device, now: now) }",
     "        (try? ControlMessage(.unpaired, [])).flatMap { transmission($0, to: device, now: now) }", "removal"),
    ("bRE2 a removal on the computer is not recorded", "RE5", AOUT,
     "        if remembered { next.removed.append(RemovedRecord(key: device.hex, erase: erase, at: now.seconds)) }\n", "", "removal"),
    ("bRE3 the phone ends the pairing and keeps the chat whatever the farewell says", "RE4", PHONE,
     "        if message.flag(\"erase\") == true, let chat = document.assistant, !LinkText.list(next.duties, has: chat) {\n            next.duties.append(chat)\n        }\n",
     "", "removal"),
    ("bRE4 the phone erases its chat on a plain removal too", "RE1", PHONE,
     "        if message.flag(\"erase\") == true, let chat = document.assistant,", "        if message.flag(\"erase\") != false, let chat = document.assistant,", "removal"),
    ("bRE5 a removed phone that is heard is told again every time (no spacing)", "RE7", AOUT,
     "        if let last = farewells[record.key], last <= now, last.adding(seconds: AssistantLink.farewellSpacingSeconds) > now {\n",
     "        if let last = farewells[record.key], last <= now, last > now {\n", "removal"),
    ("bRE6 the wrap of a removed phone that is owed an erase is not opened", "RE8", ALINK,
     "        pairings.index(of: key.hex) != nil || removal(of: key.hex, now: now) != nil\n            || (phase", "        pairings.index(of: key.hex) != nil\n            || (phase", "removal"),
    ("bRE7 a removed phone that is owed an erase is read as a pairing attempt", "RE8", AIN,
     "            if let record = removal(of: device, now: now) { return removedHeard(record, now: now) }\n",
     "", "removal"),
    ("bRE8 a removed phone that is heard is always told to erase, also one removed without erase", "RE3", AOUT,
     "        return [farewell(to: record.key, erase: record.erase, now: now), .counted(.removedHeard)].compactMap { $0 }",
     "        return [farewell(to: record.key, erase: true, now: now), .counted(.removedHeard)].compactMap { $0 }", "removal"),
    ("bRE9 the list of removed phones is not written to the pairings file", "RE10", STORE,
     "        if !removed.isEmpty { members.append(.init(\"removed\", .array(removed.map { $0.json }))) }\n", "", "removal"),
    ("bRE10 the reader takes a list of removed phones that names a key which was never removed", "RE14", STORE,
     "                guard LinkText.list(retired, has: entry.key), !removed.contains(where: { LinkText.same($0.key, entry.key) }) else {\n",
     "                guard !removed.contains(where: { LinkText.same($0.key, entry.key) }) else {\n", "removal"),
    ("bRE11 the farewell's erase flag is not a field the control schema knows", "RE4", CTYPES,
     "            return [F.possible(\"erase\", .flag)]\n", "            return []\n", "removal"),
    ("bRE12 a text that travels in parts is named once for each of its parts in the list of unanswered items", "RE16", PHONE,
     "        for item in document.items where !LinkText.list(ids, has: item.itemID) { ids.append(item.itemID) }\n",
     "        for item in document.items { ids.append(item.itemID) }\n", "removal"),
    # ---- stage S6, second session: forget keeps the chat; every removal on the computer is remembered and told again, for 30 days
    ("bRE13 'forget' by itself adds the duty to erase the chat", "RE24", PHONE,
     "        if erase, let chat = document.assistant,", "        if let chat = document.assistant,", "removal"),
    ("bRE14 'forget' drops an erase that was already owed", "RE27", PHONE,
     "        var next = Document()\n        next.duties = document.duties\n        if erase, let chat", "        var next = Document()\n        if erase, let chat", "removal"),
    ("bRE15 a plain removal is not remembered: the phone is told once", "RE19", AOUT,
     "        if remembered { next.removed.append(", "        if remembered, erase { next.removed.append(", "removal"),
    ("bRE16 the record of a removed phone never ends", "RE20", ALINK,
     "              record.at + AssistantLink.retentionSeconds > now.seconds else { return nil }\n", "              record.at >= 0 else { return nil }\n", "removal"),
    ("bRE17 a record that ended never leaves the pairings file", "RE21", AOUT,
     " || $0.at + AssistantLink.retentionSeconds <= now.seconds }\n", " }\n", "removal"),
    ("bRE18 the record of a key that left the retired list stays", "RE22", AOUT,
     "        next.removed.removeAll { !LinkText.list(next.retired, has: $0.key) || ", "        next.removed.removeAll { ", "removal"),
    ("bRE19 a clock that went back holds a farewell off", "RE23", AOUT,
     "last <= now, last.adding(seconds:", "last.adding(seconds:", "removal"),
    ("bRE20 a phone that left by itself is remembered and told again", "RE25", AIN,
     "unpairDevice(opened.signer, erase: false, remembered: false, now: now)", "unpairDevice(opened.signer, erase: false, remembered: true, now: now)", "removal"),
    ("bRE21 the reader takes a record that says erase false", "RE14", STORE,
     "            guard case .bool(true) = flag else { throw LinkRecord.Failure() }\n            erase = true\n", "            erase = flag == .bool(true)\n", "removal"),
    ("bRE22 a removed key is still known after its record ended", "RE20", ALINK,
     "        pairings.index(of: key.hex) != nil || removal(of: key.hex, now: now) != nil\n    }\n",
     "        pairings.index(of: key.hex) != nil || pairings.removed.contains { LinkText.same($0.key, key.hex) }\n    }\n", "removal"),
    ("bRE23 a plain farewell carries the erase member (as false)", "RE1", AOUT,
     "erase ? [.flag(\"erase\", true)] : []", "[.flag(\"erase\", erase)]", "removal"),
    ("bRE24 a plain removal counts as an erase that is owed", "RE2", ALINK,
     "pairings.removed.filter { $0.erase && removal(of:", "pairings.removed.filter { removal(of:", "removal"),
    ("bRE25 there is something to tell for ever once a phone was removed", "RE20", ALINK,
     "        pairings.removed.contains { removal(of: $0.key, now: now) != nil }\n", "        !pairings.removed.isEmpty\n", "removal"),
    ("bRE26 'forget' with erase ends the pairing without the duty", "RE26", PHONE,
     "        if erase, let chat = document.assistant, !LinkText.list(next.duties, has: chat) { next.duties.append(chat) }\n        guard save(next) else { return [] }\n        return [farewell, .unpaired]",
     "        guard save(next) else { return [] }\n        return [farewell, .unpaired]", "removal"),
    # ---- stage S6, correction round 2 (Codex R1): a farewell ends a request to be paired too
    ("bRE27 a phone that still waits for its pair_ok does not take the farewell (the paired-only guard comes first)", "RE32", PHONE,
     "            if message.type == .unpaired { return ended(by: message) }\n            guard phase == .paired else { return [.counted(.notReconciled)] }\n",
     "            guard phase == .paired else { return [.counted(.notReconciled)] }\n            if message.type == .unpaired { return ended(by: message) }\n", "removal"),
    ("bRE28 a phone whose file names an assistant and no pairing (its request was unanswered when the app ended) does not take the farewell", "RE39", PHONE,
     "            return ended(by: message)\n        }\n        // Only the assistant, whatever a tag says.\n",
     "            _ = message\n            return [.counted(.unknownSender)]\n        }\n        // Only the assistant, whatever a tag says.\n", "removal"),
    ("bRE29 such a phone takes a farewell that did not travel in a stored wrap", "RE40", PHONE,
     "              message.transport(sentBy: .assistant) == .durable, opened.stored else { return nil }\n",
     "              message.transport(sentBy: .assistant) == .durable else { return nil }\n", "removal"),
    ("bRE30 'forget' with erase records the duty only for a phone that knows it is paired", "RE41", PHONE,
     "        if erase, let chat = document.assistant, !LinkText.list(next.duties, has: chat) { next.duties.append(chat) }\n        guard save(next) else { return [] }\n",
     "        if erase, document.paired, let chat = document.assistant, !LinkText.list(next.duties, has: chat) { next.duties.append(chat) }\n        guard save(next) else { return [] }\n", "removal"),
    ("bRE31 a phone that forgets while its request is unanswered tells the assistant", "RE42", PHONE,
     "        let farewell = phase == .paired ? (try? ControlMessage(.unpair))", "        let farewell = phase != .unpaired ? (try? ControlMessage(.unpair))", "removal"),
    ("bRE32 the end of a pairing leaves the assistant's key in the phone's file (a farewell that is delivered again is taken again)", "RE34", PHONE,
     "        var next = Document()\n        next.duties = document.duties\n        if message.flag(\"erase\") == true",
     "        var next = Document()\n        next.assistant = document.assistant\n        next.duties = document.duties\n        if message.flag(\"erase\") == true", "removal"),
    ("bRE33 a phone whose file names an assistant and no pairing takes a late pair_ok (a pairing whose secret is gone is finished after all)", "RE39", PHONE,
     "            guard document.assistant != nil, admitsSigner(opened.signer), let message = farewell(in: opened) else {\n                return [.counted(.unknownSender)]\n            }\n",
     "            guard document.assistant != nil, admitsSigner(opened.signer), let message = farewell(in: opened) else {\n                if case .control(let other) = opened.envelope.body, other.type == .pairOK { phase = .pairing; return pairOK(other, now: now, entropy: &entropy) }\n                return [.counted(.unknownSender)]\n            }\n", "removal"),
    # Stage S10: files.
    ('bFL1 a stored file is decrypted before its hash is checked', 'FI3', CIPHER,
     '        guard LinkText.same(sha256Hex(stored), description.encryptedSHA256) else { throw Failure.hashMismatch }\n',
     '', 'files'),
    ('bFL2 the tag is not compared (changed bytes with a matching hash decrypt)', 'FI4', CIPHER,
     '              constantTimeEqual(Array(again.ciphertext) + Array(again.tag), ciphertext + tag) else { throw Failure.unauthentic }\n',
     '              true else { throw Failure.unauthentic }\n', 'files'),
    ('bFL3 `ox` is not checked after decryption', 'FI6', CIPHER,
     '        if let original = description.originalSHA256, !LinkText.same(sha256Hex(plain), original) {\n',
     '        if let original = description.originalSHA256, false, !LinkText.same(sha256Hex(plain), original) {\n', 'files'),
    ("bFL4 an upload's authorization also authorizes a delete", 'FI10', CIPHER,
     '        guard event.tagValues("t").count == 1, LinkText.same(event.tagValues("t")[0], action.rawValue) else { throw Failure.wrongAction }\n',
     '', 'files'),
    ('bFL5 an expired authorization is taken', 'FI12', CIPHER,
     'let expiry = Int64(event.tagValues("expiration")[0]), expiry > now else {',
     'let expiry = Int64(event.tagValues("expiration")[0]), expiry > now - 1_000_000 else {', 'files'),
    ('bFL6 the reader takes `name` on a text', 'FI31', ENV,
     '        if !isFile, fileName != nil { throw Failure.misplaced("name") }\n',
     '', 'files'),
    ('bFL7 an inline file may carry a fallback URL', 'FI20', ENV,
     '            guard description.fallbackURLs.isEmpty else { throw Failure.misplaced("fallback") }\n',
     '', 'files'),
    ('bFL8 a file that is not inline may be split into parts', 'FI22', ENV,
     '!(rumor.kind == DirectMessage.chatKind || (isFile && inline))',
     '!(rumor.kind == DirectMessage.chatKind || isFile)', 'files'),
    ("bFL9 an inline file's content is not checked to be base64", 'FI19', ENV,
     '            guard LinkEnvelope.plausibleBase64Piece(rumor.content) else { throw Failure.tag("inline") }\n',
     '', 'files'),
    ("bFL10 the assistant puts together a group whose parts are a text's and a file's", 'FI28', AIN,
     '                      held.allSatisfy({ $0.utf8.first == mark.utf8.first }) else {',
     '                      true else {', 'files'),
    ("bFL11 the phone puts together a group whose parts are a file's and a text's", 'FI27', CHUNK,
     '            guard continues(part, number: number), self.file == file else {',
     '            guard continues(part, number: number) else {', 'files'),
    ('bFL12 a host-chosen id the outgoing log holds can be chosen again', 'FI29', AOUT,
     '                  !outbox.entries.contains(where: { OutboxEntry.belongs($0.id, to: chosen) }) else { throw LinkFailure.transport }',
     '                  true else { throw LinkFailure.transport }', 'files'),
    ("bFL13 an entry's parts do not count as the entry (a split file is not owed while its parts are)", 'FI30', STORE,
     '        LinkText.same(id, messageID) || id.utf8.starts(with: Array((messageID + ".").utf8))',
     '        LinkText.same(id, messageID)', 'files'),
    ('bFL14 base64 that is not canonical is taken', 'FI8', CIPHER,
     '        guard LinkText.same(base64(bytes), text) else { return nil }\n',
     '', 'files'),
    ("bFL15 a phone's file reaches the assistant without its name and class", 'FI24', AIN,
     '            made.fileName = envelope.fileName\n            made.fileClass = envelope.fileClass\n',
     '', 'files'),
    # Stage S10 after the rebase onto S9b: the audience of the copy of a phone's file (plan §5.2).
    ("bFL16 `.devices` naming a phone that is not paired writes for the others", 'FI33', AOUT,
     '            for device in chosen where pairings.index(of: device.hex) == nil { throw LinkFailure.unknownDevice }\n',
     '', 'files'),
    ("bFL17 `.devices` writes for every paired phone", 'FI32', AOUT,
     'keys = pairings.devices.map { $0.key }.filter { key in chosen.contains { LinkText.same($0.hex, key) } }',
     'keys = pairings.devices.map { $0.key }', 'files'),
    # ---- Stage S11: a relay set announced by the assistant (plan §4.5)
    ("bRL1 the announced set is not adopted", "LR1", PHONE, "        if let adopted { next.relays = adopted }\n", "        if let adopted { _ = adopted }\n", "relays"),
    ("bRL2 the announced set is adopted before its entry is stored", "LR5", PHONE, "                announcedRelays[number] = set\n", "                announcedRelays[number] = set\n                document.relays = set\n", "relays"),
    ("bRL3 an empty set is adopted (the phone is left with no relay)", "LR4", PHONE, "               !set.isEmpty, set.count <= 8, set.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 512 }) {\n", "               set.count <= 8, set.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 512 }) {\n", "relays"),
    # Stage S11: the library's lastHeard moves only on a live delivery.
    ("bLH1 any delivery makes the phone heard (receive)", "LH2", SRC + "AssistantLink+Incoming.swift",
     "        if live { sessions[device, default: Session()].lastHeard = now }\n", "        sessions[device, default: Session()].lastHeard = now\n", "presence"),
    ("bLH2 a hello served as backlog makes the phone heard", "LH1", SRC + "AssistantLink+Outgoing.swift",
     "lastHeard: live ? now : current?.lastHeard, number: number, theirs: theirs)", "lastHeard: now, number: number, theirs: theirs)", "presence"),
    ("bLH3 a pairing served as backlog makes the new phone heard", "LH4", SRC + "AssistantLink+Outgoing.swift",
     "Session(challenge: nil, reconciled: false, lastHeard: live ? now : nil, number: 0)", "Session(challenge: nil, reconciled: false, lastHeard: now, number: 0)", "presence"),
]

# K3 needs a constructor that skips the curve check; it is appended to the
# mutated file so the break compiles.
EXTRA = {
    "K3": (KEYS, "\nfunc LinkPublicKeyUnchecked(_ coordinate: [UInt8]) throws -> Bool { coordinate.count == 32 }\n"),
}

MANIFEST = """// swift-tools-version:6.0
import PackageDescription
let package = Package(
    name: "phonelink-break",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "%(checkouts)s/swift-secp256k1"),
        .package(path: "%(checkouts)s/swift-argument-parser"),%(crypto_dependency)s
    ],
    targets: [
        .target(
            name: "BrigliaLink",
            dependencies: [.product(name: "P256K", package: "swift-secp256k1"),%(crypto_product)s],
            path: "BrigliaLink/Sources/BrigliaLink"
        ),
        .executableTarget(
            name: "phonelink-check",
            dependencies: ["BrigliaLink", .product(name: "ArgumentParser", package: "swift-argument-parser")],
            path: "Host",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
"""


def run(cmd, cwd, timeout=1800):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout)


SWIFTPM_FLAGS = []


def build(tree):
    extra = ["--build-system", "native"] if sys.platform == "darwin" else ["-j", "2"]
    r = run(["swift", "build", "--product", "phonelink-check"] + extra + SWIFTPM_FLAGS, tree)
    if r.returncode != 0:
        raise RuntimeError("build failed:\n" + (r.stdout + r.stderr)[-2500:])
    return tree / ".build" / "debug" / "phonelink-check"


def selftest(binary, tree, group):
    return run([str(binary), "--vectors", str(tree / "BrigliaLink" / "Vectors"), "--only", group], tree, timeout=600)


def mutate(tree, rel, old, new, label):
    path = tree / rel
    if old is CHMOD:                     # the break is a directory that cannot be listed
        path.chmod(int(new, 8))
        return CHMOD
    if old is None:                      # the break is a new file
        if path.exists():
            raise RuntimeError(f"{rel} already exists")
        path.write_text(new, encoding="utf-8")
        return None
    text = path.read_text(encoding="utf-8")
    if text.count(old) != 1:
        raise RuntimeError(f"break anchor moved: {rel}: {old[:80]!r} (found {text.count(old)})")
    changed = text.replace(old, new)
    extra = EXTRA.get(label.split()[0])
    if extra and extra[0] == rel:
        changed += extra[1]
    path.write_text(changed, encoding="utf-8")
    return text


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--check-anchors", action="store_true")
    ap.add_argument("--matcher-selftest", action="store_true")
    ap.add_argument("--keep")
    ap.add_argument("--swiftpm-flag", action="append", default=[])
    args = ap.parse_args()
    if args.matcher_selftest:
        return break_matcher.run_matcher_selftest()
    SWIFTPM_FLAGS.extend(args.swiftpm_flag)
    labels = [b[0].split()[0] for b in BREAKS]
    assert len(labels) == len(set(labels)), "duplicate break labels"
    if args.check_anchors:
        bad = 0
        for label, _, rel, old, new, _ in BREAKS:
            if old is CHMOD:
                continue
            if old is None:
                if (ROOT / rel).exists():
                    bad += 1
                    print(f"✖ {label}: {rel} exists")
                continue
            source = HOST if rel.startswith("Host/") else ROOT / rel
            n = source.read_text(encoding="utf-8").count(old)
            if n != 1 or old == new:
                bad += 1
                print(f"✖ {label}: anchor found {n} time(s)" + (" (no-op)" if old == new else ""))
        print(f"{len(BREAKS) - bad}/{len(BREAKS)} anchors unique")
        return 1 if bad else 0
    checkouts = ROOT / ".build" / "checkouts"
    for needed in ("swift-secp256k1", "swift-argument-parser") + (("swift-crypto",) if sys.platform != "darwin" else ()):
        if not (checkouts / needed).is_dir():
            print(f"✖ {checkouts / needed} is missing: build the repository once first")
            return 1
    work = Path(args.keep) if args.keep else Path(tempfile.mkdtemp(prefix="briglia-phonelinkbreak-"))
    tree = work / "tree"
    if tree.exists():
        shutil.rmtree(tree)
    tree.mkdir(parents=True)
    shutil.copytree(ROOT / "BrigliaLink", tree / "BrigliaLink")
    (tree / "Host").mkdir()
    shutil.copy2(HOST, tree / "Host" / "PhoneLinkSelftest.swift")
    (tree / "Host" / "main.swift").write_text("PhoneLinkSelftest.main()\n")
    linux = sys.platform != "darwin"
    (tree / "Package.swift").write_text(MANIFEST % {
        "checkouts": str(checkouts),
        "crypto_dependency": f'\n        .package(path: "{checkouts}/swift-crypto"),' if linux else "",
        "crypto_product": ' .product(name: "Crypto", package: "swift-crypto"),' if linux else "",
    })
    failures = executed = 0
    kinds = {}
    preconditions = break_matcher.precondition_lines(ROOT, ["BrigliaLink/Sources/BrigliaLink/SelfCheck*.swift", "TelegramConcierge/CLI/PhoneLinkSelftest*.swift"])
    try:
        binary = build(tree)
        groups = sorted({b[5] for b in BREAKS})
        total = 0
        for group in groups:
            r = selftest(binary, tree, group)
            ok = r.returncode == 0 and "✖" not in r.stdout
            total += sum(1 for line in r.stdout.splitlines() if line.startswith("✔"))
            print(("✔" if ok else "✖") + f" positive control: the unmodified copy passes --only {group}", flush=True)
            if not ok:
                print((r.stdout + r.stderr)[-3000:])
                return 1
        print(f"  ({total} checks in the groups used)", flush=True)
        for label, check, rel, old, new, group in BREAKS:
            if args.only and label.split()[0] not in args.only.split(","):
                continue
            executed += 1
            try:
                original = mutate(tree, rel, old, new, label)
            except RuntimeError as e:
                failures += 1
                print(f"✖ {label}: {e}", flush=True)
                continue
            try:
                binary = build(tree)
                verdict = None
                out = ""
                for attempt in (1, 2):
                    try:
                        r = selftest(binary, tree, group)
                    except subprocess.TimeoutExpired:
                        verdict = "hung"
                        break
                    out = r.stdout + r.stderr
                    # (R5: `✖ <check> ` with its space; a setup failure is
                    # inconclusive, never caught.)
                    verdict = break_matcher.judge(out, r.returncode, check, preconditions)
                    if verdict != "inconclusive":
                        break
                    print(f"  … {label}: inconclusive (a setup guard failed), attempt {attempt}", flush=True)
                if verdict == "hung":
                    failures += 1
                    print(f"✖ {label}: the selftest hung (timeout)", flush=True)
                    continue
                kinds[verdict] = kinds.get(verdict, 0) + 1
                if verdict in ("assertion", "precondition"):
                    print(f"✔ caught: {label}  [{check}]" + ("  (on a precondition line)" if verdict == "precondition" else ""), flush=True)
                else:
                    failures += 1
                    why = "INCONCLUSIVE twice: a setup guard failed" if verdict == "inconclusive" else "NOT caught"
                    print(f"✖ {why}: {label}  [{check}] (exit {r.returncode})", flush=True)
                    if args.verbose:
                        print(out[-2500:])
            except RuntimeError as e:
                failures += 1
                print(f"✖ {label}: {str(e)[:1500]}", flush=True)
            finally:
                if original is CHMOD:
                    (tree / rel).chmod(0o755)
                elif original is None:
                    (tree / rel).unlink()
                else:
                    (tree / rel).write_text(original, encoding="utf-8")
        break_matcher.report(executed, failures, kinds)
        return 1 if failures else 0
    finally:
        if not args.keep:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    import os
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
