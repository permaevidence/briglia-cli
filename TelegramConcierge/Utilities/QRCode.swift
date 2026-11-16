import Foundation

/// A QR code encoder for the phone pairing code (phone plan §5.1): byte
/// mode, error-correction level M, versions 1 to 10 (up to 213 bytes, which
/// is `PairingOffer.maximumPayloadBytes`). A port of the website's encoder
/// (`briglia-website/app/qr/qrlib.mjs`), which was cross-checked against a
/// decoder; the phone-channel selftest compares this one with matrices
/// that encoder produced, module for module, and the same mask is chosen
/// by the same penalty rule.
///
/// It draws nothing by itself: the menu page gets the rows as text and
/// paints squares, the terminal gets half-block characters.
enum QRCode {
    struct Matrix: Equatable {
        let version: Int
        /// `modules[row][column]`, true for a dark module.
        let modules: [[Bool]]

        var size: Int { modules.count }

        /// One string of `0` and `1` per row (what the menu page paints).
        var rows: [String] {
            modules.map { row in String(row.map { $0 ? "1" : "0" }) }
        }

        /// The code for a terminal with a dark or a light background: two
        /// rows of modules per line of text, a quiet zone of four modules,
        /// light modules as blocks (so the code is dark on light, as
        /// scanners expect, whatever the terminal's colours are).
        func terminalLines() -> [String] {
            let quiet = 4
            let side = size + 2 * quiet
            func light(_ row: Int, _ column: Int) -> Bool {
                let r = row - quiet, c = column - quiet
                guard r >= 0, r < size, c >= 0, c < size else { return true }
                return !modules[r][c]
            }
            var lines: [String] = []
            var row = 0
            while row < side {
                var line = ""
                for column in 0..<side {
                    switch (light(row, column), row + 1 < side ? light(row + 1, column) : true) {
                    case (true, true): line += "\u{2588}"
                    case (true, false): line += "\u{2580}"
                    case (false, true): line += "\u{2584}"
                    case (false, false): line += " "
                    }
                }
                lines.append(line)
                row += 2
            }
            return lines
        }
    }

    static let maximumVersion = 10
    /// Level M: for each version, its blocks as (data codewords, error
    /// correction codewords).
    private static let blocks: [[(data: Int, ec: Int)]] = [
        [],
        [(16, 10)], [(28, 16)], [(44, 26)], [(32, 18), (32, 18)], [(43, 24), (43, 24)],
        [(27, 16), (27, 16), (27, 16), (27, 16)], [(31, 18), (31, 18), (31, 18), (31, 18)],
        [(38, 22), (38, 22), (39, 22), (39, 22)], [(36, 22), (36, 22), (36, 22), (37, 22), (37, 22)],
        [(43, 26), (43, 26), (43, 26), (43, 26), (44, 26)],
    ]
    private static let alignment: [[Int]] = [
        [], [], [6, 18], [6, 22], [6, 26], [6, 30], [6, 34], [6, 22, 38], [6, 24, 42], [6, 26, 46], [6, 28, 50],
    ]

    /// How many bytes a version holds (byte mode, level M).
    static func capacity(version: Int) -> Int {
        let data = blocks[version].reduce(0) { $0 + $1.data }
        return data - (version < 10 ? 2 : 3)
    }

    /// The code for `text`, or nil when it does not fit version 10.
    static func encode(_ text: String) -> Matrix? {
        let payload = Array(text.utf8)
        guard let version = (1...maximumVersion).first(where: { capacity(version: $0) >= payload.count }) else { return nil }
        let size = 17 + 4 * version
        let codewords = codewords(payload, version: version)
        var base = [[Bool]](repeating: [Bool](repeating: false, count: size), count: size)
        var function = base
        placeFunctionPatterns(&base, &function, version: version)
        placeData(&base, function, codewords)
        var best: (score: Int, modules: [[Bool]])?
        for mask in 0..<8 {
            var modules = base
            for row in 0..<size {
                for column in 0..<size where !function[row][column] && maskBit(mask, row, column) {
                    modules[row][column].toggle()
                }
            }
            placeFormat(&modules, mask: mask)
            let score = penalty(modules)
            if best == nil || score < (best?.score ?? 0) { best = (score, modules) }
        }
        return best.map { Matrix(version: version, modules: $0.modules) }
    }

    // MARK: Codewords

    private static func codewords(_ payload: [UInt8], version: Int) -> [UInt8] {
        let layout = blocks[version]
        let total = layout.reduce(0) { $0 + $1.data }
        var bits: [Bool] = []
        func put(_ value: Int, _ count: Int) {
            for shift in stride(from: count - 1, through: 0, by: -1) { bits.append((value >> shift) & 1 == 1) }
        }
        put(4, 4)
        put(payload.count, version < 10 ? 8 : 16)
        for byte in payload { put(Int(byte), 8) }
        put(0, min(4, total * 8 - bits.count))
        while bits.count % 8 != 0 { bits.append(false) }
        var data: [UInt8] = []
        for start in stride(from: 0, to: bits.count, by: 8) {
            var byte: UInt8 = 0
            for bit in bits[start..<start + 8] { byte = byte << 1 | (bit ? 1 : 0) }
            data.append(byte)
        }
        var pad = 0
        while data.count < total {
            data.append(pad % 2 == 0 ? 0xec : 0x11)
            pad += 1
        }
        var blockData: [[UInt8]] = []
        var position = 0
        for block in layout {
            blockData.append(Array(data[position..<position + block.data]))
            position += block.data
        }
        let blockEC = zip(blockData, layout).map { reedSolomon($0, $1.ec) }
        var out: [UInt8] = []
        for index in 0..<(layout.map { $0.data }.max() ?? 0) {
            for block in blockData where index < block.count { out.append(block[index]) }
        }
        for index in 0..<layout[0].ec {
            for block in blockEC { out.append(block[index]) }
        }
        return out
    }

    private static func multiply(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var x = Int(a), y = Int(b), product = 0
        while y > 0 {
            if y & 1 == 1 { product ^= x }
            x <<= 1
            if x & 0x100 != 0 { x ^= 0x11d }
            y >>= 1
        }
        return UInt8(product)
    }

    /// The remainder of `data` by the generator with roots 2^0 … 2^(count-1).
    private static func reedSolomon(_ data: [UInt8], _ count: Int) -> [UInt8] {
        var generator = [UInt8](repeating: 0, count: count)
        generator[count - 1] = 1
        var root: UInt8 = 1
        for _ in 0..<count {
            for index in 0..<count {
                generator[index] = multiply(generator[index], root)
                if index + 1 < count { generator[index] ^= generator[index + 1] }
            }
            root = multiply(root, 2)
        }
        var remainder = [UInt8](repeating: 0, count: count)
        for byte in data {
            let factor = byte ^ remainder.removeFirst()
            remainder.append(0)
            for index in 0..<count { remainder[index] ^= multiply(generator[index], factor) }
        }
        return remainder
    }

    // MARK: Modules

    private static func placeFunctionPatterns(_ modules: inout [[Bool]], _ function: inout [[Bool]], version: Int) {
        let size = modules.count
        func set(_ row: Int, _ column: Int, _ dark: Bool) {
            guard row >= 0, row < size, column >= 0, column < size else { return }
            modules[row][column] = dark
            function[row][column] = true
        }
        for index in 0..<size {
            set(6, index, index % 2 == 0)
            set(index, 6, index % 2 == 0)
        }
        for (row, column) in [(3, 3), (3, size - 4), (size - 4, 3)] {
            for dy in -4...4 {
                for dx in -4...4 {
                    let distance = max(abs(dx), abs(dy))
                    set(row + dy, column + dx, distance != 2 && distance != 4)
                }
            }
        }
        let centres = alignment[version]
        for (i, row) in centres.enumerated() {
            for (j, column) in centres.enumerated() {
                let last = centres.count - 1
                if (i == 0 && j == 0) || (i == 0 && j == last) || (i == last && j == 0) { continue }
                for dy in -2...2 {
                    for dx in -2...2 { set(row + dy, column + dx, max(abs(dx), abs(dy)) != 1) }
                }
            }
        }
        // The format areas (filled per mask) and the dark module.
        for index in 0..<9 {
            if index != 6 {
                set(8, index, false)
                set(index, 8, false)
            }
        }
        for index in 0..<8 {
            set(8, size - 1 - index, false)
            set(size - 1 - index, 8, false)
        }
        set(size - 8, 8, true)
        if version >= 7 {
            var remainder = version
            for _ in 0..<12 { remainder = (remainder << 1) ^ ((remainder >> 11) * 0x1f25) }
            let bits = version << 12 | remainder
            for index in 0..<18 {
                let dark = (bits >> index) & 1 == 1
                let a = size - 11 + index % 3, b = index / 3
                set(b, a, dark)
                set(a, b, dark)
            }
        }
    }

    private static func placeFormat(_ modules: inout [[Bool]], mask: Int) {
        let size = modules.count
        // Level M is 00.
        let data = mask
        var remainder = data
        for _ in 0..<10 { remainder = (remainder << 1) ^ ((remainder >> 9) * 0x537) }
        let bits = (data << 10 | remainder) ^ 0x5412
        func bit(_ index: Int) -> Bool { (bits >> index) & 1 == 1 }
        for index in 0...5 { modules[index][8] = bit(index) }
        modules[7][8] = bit(6)
        modules[8][8] = bit(7)
        modules[8][7] = bit(8)
        for index in 9..<15 { modules[8][14 - index] = bit(index) }
        for index in 0..<8 { modules[8][size - 1 - index] = bit(index) }
        for index in 8..<15 { modules[size - 15 + index][8] = bit(index) }
        modules[size - 8][8] = true
    }

    private static func placeData(_ modules: inout [[Bool]], _ function: [[Bool]], _ codewords: [UInt8]) {
        let size = modules.count
        var index = 0
        var right = size - 1
        while right >= 1 {
            if right == 6 { right = 5 }
            for vertical in 0..<size {
                for offset in 0..<2 {
                    let column = right - offset
                    let upward = (right + 1) & 2 == 0
                    let row = upward ? size - 1 - vertical : vertical
                    if !function[row][column], index < codewords.count * 8 {
                        modules[row][column] = (codewords[index >> 3] >> (7 - UInt8(index & 7))) & 1 == 1
                        index += 1
                    }
                }
            }
            right -= 2
        }
    }

    private static func maskBit(_ mask: Int, _ row: Int, _ column: Int) -> Bool {
        switch mask {
        case 0: return (row + column) % 2 == 0
        case 1: return row % 2 == 0
        case 2: return column % 3 == 0
        case 3: return (row + column) % 3 == 0
        case 4: return (row / 2 + column / 3) % 2 == 0
        case 5: return (row * column) % 2 + (row * column) % 3 == 0
        case 6: return ((row * column) % 2 + (row * column) % 3) % 2 == 0
        default: return ((row + column) % 2 + (row * column) % 3) % 2 == 0
        }
    }

    private static func penalty(_ modules: [[Bool]]) -> Int {
        let size = modules.count
        var score = 0
        let columns = (0..<size).map { column in modules.map { $0[column] } }
        for lines in [modules, columns] {
            for line in lines {
                var run = 1
                for index in 1..<size {
                    if line[index] == line[index - 1] {
                        run += 1
                    } else {
                        if run >= 5 { score += 3 + run - 5 }
                        run = 1
                    }
                }
                if run >= 5 { score += 3 + run - 5 }
            }
        }
        for row in 0..<size - 1 {
            for column in 0..<size - 1 {
                let value = modules[row][column]
                if modules[row][column + 1] == value, modules[row + 1][column] == value, modules[row + 1][column + 1] == value { score += 3 }
            }
        }
        let forward = [true, false, true, true, true, false, true, false, false, false, false]
        let backward = Array(forward.reversed())
        for lines in [modules, columns] {
            for line in lines where size >= 11 {
                for start in 0...(size - 11) {
                    let window = Array(line[start..<start + 11])
                    if window == forward || window == backward { score += 40 }
                }
            }
        }
        let dark = modules.reduce(0) { $0 + $1.filter { $0 }.count }
        let ratio = dark * 100 / (size * size)
        score += abs(ratio - 50) / 5 * 10
        return score
    }
}
