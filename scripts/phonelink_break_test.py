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

ROOT = Path(__file__).resolve().parent.parent
HOST = ROOT / "TelegramConcierge" / "CLI" / "PhoneLinkSelftest.swift"   # copied to Host/ in the scratch package
SRC = "BrigliaLink/Sources/BrigliaLink/"
VEC = "BrigliaLink/Vectors/"
CHACHA, DIGEST, KEYS, NIP44, JSON_, EVENT = (SRC + n for n in (
    "ChaCha20.swift", "LinkDigest.swift", "LinkKeys.swift", "NIP44.swift", "LinkJSON.swift", "NostrEvent.swift"))
WRAP, DM, RELAY, BYTES, PINS = (SRC + n for n in (
    "GiftWrap.swift", "DirectMessage.swift", "RelayEvents.swift", "LinkBytes.swift", "SelfCheck+Pins.swift"))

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
    ("A9 a port that cannot be read is taken for the default port", "AU16", RELAY,
     "                  let value = Int(String(decoding: portText, as: UTF8.self)), value >= 1, value <= 65_535 else { return nil }\n            port = value",
     "                  let value = Int(String(decoding: portText, as: UTF8.self)), value >= 1, value <= 65_535 else { return String(decoding: Array((secure ? \"wss://\" : \"ws://\").utf8) + host.map(lowered) + Array(\":\\(port)/\".utf8), as: UTF8.self) }\n            port = value", "events"),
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
    ap.add_argument("--keep")
    ap.add_argument("--swiftpm-flag", action="append", default=[])
    args = ap.parse_args()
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
                try:
                    r = selftest(binary, tree, group)
                except subprocess.TimeoutExpired:
                    failures += 1
                    print(f"✖ {label}: the selftest hung (timeout)", flush=True)
                    continue
                out = r.stdout + r.stderr
                named = [line for line in out.splitlines() if line.startswith("✖ " + check)]
                if r.returncode != 0 and named:
                    print(f"✔ caught: {label}  [{check}]", flush=True)
                    if args.verbose:
                        print("    " + named[0][:200])
                else:
                    failures += 1
                    print(f"✖ NOT caught: {label}  [{check}] (exit {r.returncode}, named check failed: {bool(named)})", flush=True)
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
        print(f"\n{executed - failures}/{executed} deliberate breaks caught", flush=True)
        return 1 if failures else 0
    finally:
        if not args.keep:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
