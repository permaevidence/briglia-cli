/// ChaCha20 (RFC 8439 §2.3, §2.4): the raw stream cipher, 32-byte key,
/// 12-byte nonce, 32-bit block counter. NIP-44 uses it without Poly1305, and
/// neither CryptoKit nor swift-crypto offers the bare stream, so it is
/// written here. Guarded by the RFC's own vectors and the official NIP-44
/// vectors (the self-check), and by a second implementation (the fixtures).
enum ChaCha20 {
    static let keyLength = 32
    static let nonceLength = 12
    static let blockLength = 64

    /// "expand 32-byte k", little-endian words.
    private static let constants: [UInt32] = [0x6170_7865, 0x3320_646e, 0x7962_2d32, 0x6b20_6574]

    private static func littleEndianWord(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }

    private static func rotateLeft(_ value: UInt32, _ count: UInt32) -> UInt32 {
        value << count | value >> (32 - count)
    }

    private static func quarterRound(_ state: inout [UInt32], _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
        state[a] = state[a] &+ state[b]; state[d] = rotateLeft(state[d] ^ state[a], 16)
        state[c] = state[c] &+ state[d]; state[b] = rotateLeft(state[b] ^ state[c], 12)
        state[a] = state[a] &+ state[b]; state[d] = rotateLeft(state[d] ^ state[a], 8)
        state[c] = state[c] &+ state[d]; state[b] = rotateLeft(state[b] ^ state[c], 7)
    }

    /// One 64-byte key-stream block (RFC 8439 §2.3).
    static func block(key: [UInt8], counter: UInt32, nonce: [UInt8]) -> [UInt8] {
        precondition(key.count == keyLength && nonce.count == nonceLength, "ChaCha20 key or nonce length")
        var initial = constants
        for index in 0..<8 { initial.append(littleEndianWord(key, index * 4)) }
        initial.append(counter)
        for index in 0..<3 { initial.append(littleEndianWord(nonce, index * 4)) }
        var state = initial
        for _ in 0..<10 {
            quarterRound(&state, 0, 4, 8, 12)
            quarterRound(&state, 1, 5, 9, 13)
            quarterRound(&state, 2, 6, 10, 14)
            quarterRound(&state, 3, 7, 11, 15)
            quarterRound(&state, 0, 5, 10, 15)
            quarterRound(&state, 1, 6, 11, 12)
            quarterRound(&state, 2, 7, 8, 13)
            quarterRound(&state, 3, 4, 9, 14)
        }
        var out: [UInt8] = []
        out.reserveCapacity(blockLength)
        for index in 0..<16 {
            let word = state[index] &+ initial[index]
            out.append(UInt8(word & 0xff))
            out.append(UInt8(word >> 8 & 0xff))
            out.append(UInt8(word >> 16 & 0xff))
            out.append(UInt8(word >> 24))
        }
        return out
    }

    /// Encrypts or decrypts (the same operation) starting at block
    /// `initialCounter`. NIP-44 starts at 0; the RFC's examples start at 1.
    /// The counter never wraps: the input is refused first.
    static func applyKeyStream(key: [UInt8], nonce: [UInt8], initialCounter: UInt32 = 0, _ input: [UInt8]) -> [UInt8] {
        let blocks = (input.count + blockLength - 1) / blockLength
        precondition(UInt64(initialCounter) + UInt64(blocks) <= UInt64(UInt32.max) + 1, "ChaCha20 counter would wrap")
        var out: [UInt8] = []
        out.reserveCapacity(input.count)
        var counter = initialCounter
        var offset = 0
        while offset < input.count {
            let keyStream = block(key: key, counter: counter, nonce: nonce)
            let count = min(blockLength, input.count - offset)
            for index in 0..<count { out.append(input[offset + index] ^ keyStream[index]) }
            offset += count
            counter &+= 1
        }
        return out
    }
}
