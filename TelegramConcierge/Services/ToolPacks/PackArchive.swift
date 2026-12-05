import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Archive listings and their rules (plan v7.2 §4.6 "Extraction")
//
// Every archive is LISTED before anything is extracted, by Briglia's own
// readers (no text parsing of `tar -tv` or `unzip -Z`, whose formats differ
// between bsdtar, GNU tar and Info-ZIP):
// - tar streams (tar.gz through `gzip -dc`, a deb's data.tar.xz through
//   `xz -dc`): a ustar/pax/GNU header reader;
// - zip: the central directory;
// - deb: an `ar` reader (only `data.tar.*` is ever extracted; maintainer
//   scripts never are).
// The listing is then checked against the rules below, and after extraction
// the tree is walked again with lstat (`PackExtractor`): the listing is
// never the final word.

struct PackArchiveEntry: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case file, dir, symlink, hardlink, device, fifo, socket, other(String) }
    /// Normalised: no leading `./`, no trailing `/`.
    var path: String
    var kind: Kind
    var size: Int64
    var mode: UInt32
    /// Symlink target as stored, or a hardlink's (normalised) target path;
    /// nil when it cannot be read before extraction (a compressed zip link,
    /// re-checked by the post-extraction walk).
    var linkTarget: String?
}

struct PackArchiveViolation: Error, CustomStringConvertible, Equatable {
    var member: String?
    var reason: String
    var description: String { member.map { "\($0): \(reason)" } ?? reason }
}

enum PackArchivePath {
    /// Strips leading `./` and one trailing `/`. Returns nil for the archive
    /// root itself (`.`, `./`), which carries nothing to extract.
    static func normalise(_ raw: String) -> String? {
        var s = raw
        while s.hasPrefix("./") { s.removeFirst(2) }
        if s == "." || s.isEmpty { return nil }
        if s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// The structural rules every member must pass, selected or not:
    /// relative, no `.`/`..`/empty parts, no control characters or
    /// backslashes, at most 1024 bytes.
    static func problem(_ p: String) -> String? {
        if p.isEmpty { return "empty member name" }
        if p.hasPrefix("/") { return "absolute path" }
        if p.utf8.count > 1024 { return "member name longer than 1024 bytes" }
        if p.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f || $0 == "\\" }) {
            return "control character or backslash in the member name"
        }
        for part in p.split(separator: "/", omittingEmptySubsequences: false) {
            if part.isEmpty { return "empty path component" }
            if part == ".." { return "`..` path component" }
            if part == "." { return "`.` path component" }
        }
        return nil
    }

    /// Lexical resolution of a symlink stored at `member` (relative to the
    /// archive root): nil when the target is absolute or climbs above the
    /// root at any point.
    static func resolveLink(member: String, target: String) -> String? {
        guard !target.isEmpty, !target.hasPrefix("/") else { return nil }
        var stack = member.split(separator: "/").map(String.init)
        stack.removeLast()
        for part in target.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                guard !stack.isEmpty else { return nil }
                stack.removeLast()
            } else {
                stack.append(String(part))
            }
        }
        return stack.joined(separator: "/")
    }

    /// Resolution through the whole link graph (round-1 review, R1): walks
    /// `start` (relative to the root) component by component, substituting
    /// every component that is itself a link (`links`: path → target, keys
    /// as `collisionKey`), at most 40 substitutions. nil when the walk climbs
    /// above the root, meets an absolute target, or loops.
    static func resolveThroughLinks(_ start: String, links: [String: String], foldCase: Bool) -> String? {
        var pending = start.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var stack: [String] = []
        var hops = 0
        while !pending.isEmpty {
            let c = pending.removeFirst()
            if c == "." { continue }
            if c == ".." {
                guard !stack.isEmpty else { return nil }
                stack.removeLast(); continue
            }
            let candidate = (stack + [c]).joined(separator: "/")
            if let t = links[collisionKey(candidate, foldCase: foldCase)] {
                hops += 1
                guard hops <= 40, !t.isEmpty, !t.hasPrefix("/") else { return nil }
                pending = t.split(separator: "/", omittingEmptySubsequences: true).map(String.init) + pending
                continue
            }
            stack.append(c)
        }
        return stack.joined(separator: "/")
    }

    /// The link stored at `member` stays inside the root, through every
    /// intermediate link.
    static func linkStaysInside(member: String, target: String, links: [String: String], foldCase: Bool) -> Bool {
        guard !target.isEmpty, !target.hasPrefix("/") else { return false }
        let parent = member.split(separator: "/").dropLast().joined(separator: "/")
        return resolveThroughLinks(parent.isEmpty ? target : parent + "/" + target, links: links, foldCase: foldCase) != nil
    }

    /// Case- and normalisation-insensitive key on macOS (APFS is case- and
    /// normalisation-insensitive by default), exact elsewhere.
    static func collisionKey(_ p: String, foldCase: Bool) -> String {
        foldCase ? p.precomposedStringWithCanonicalMapping.lowercased() : p
    }
}

// MARK: - The extract map

/// One `extract` entry, parsed (§5.1 `extract[{from,to}]`).
/// - `from` ending in `/`: a directory whose CONTENTS go to `to` ("" = the
///   payload root);
/// - otherwise an exact member, placed at `to` (non-empty);
/// - `skip-deb:<prefix>` (deb-tarball only): debs whose file name starts
///   with the prefix are not opened at all (§25.3 item 12).
/// Members no entry selects are listed and structurally checked but never
/// placed in the payload (the fonts zips keep 19 files of many; §25.3 item 6).
struct PackExtractRule: Equatable, Sendable {
    enum Form: Equatable, Sendable { case directory(String), file(String), skipDeb(String) }
    var form: Form
    var to: String
    var raw: PackExtract

    static func parse(_ rules: [PackExtract], kind: String) throws -> [PackExtractRule] {
        var out: [PackExtractRule] = []
        for e in rules {
            if e.from.hasPrefix("skip-deb:") {
                let prefix = String(e.from.dropFirst("skip-deb:".count))
                guard kind == "deb-tarball", !prefix.isEmpty, !prefix.contains("/"), e.to.isEmpty else {
                    throw PackArchiveViolation(member: nil, reason: "invalid skip-deb rule \(e.from)")
                }
                out.append(PackExtractRule(form: .skipDeb(prefix), to: "", raw: e))
                continue
            }
            guard e.to.isEmpty || PackArchivePath.problem(e.to) == nil else {
                throw PackArchiveViolation(member: nil, reason: "extract target \(e.to) is not a safe relative path")
            }
            if e.from.hasSuffix("/") {
                let dir = String(e.from.dropLast())
                guard dir.isEmpty || PackArchivePath.problem(dir) == nil else {
                    throw PackArchiveViolation(member: nil, reason: "extract source \(e.from) is not a safe relative path")
                }
                out.append(PackExtractRule(form: .directory(dir), to: e.to, raw: e))
            } else {
                guard PackArchivePath.problem(e.from) == nil, !e.to.isEmpty else {
                    throw PackArchiveViolation(member: nil, reason: "extract entry \(e.from) → \(e.to) is not a file mapping")
                }
                out.append(PackExtractRule(form: .file(e.from), to: e.to, raw: e))
            }
        }
        guard out.contains(where: { if case .skipDeb = $0.form { return false }; return true }) else {
            throw PackArchiveViolation(member: nil, reason: "the extract map selects nothing")
        }
        return out
    }

    /// Where a member lands in the payload; nil when this rule does not
    /// select it. A directory rule's own folder maps to `to` itself.
    func destination(of member: String) -> String? {
        switch form {
        case .skipDeb: return nil
        case .file(let f): return member == f ? to : nil
        case .directory(let d):
            if d.isEmpty { return to.isEmpty ? member : to + "/" + member }
            if member == d { return to }
            guard member.hasPrefix(d + "/") else { return nil }
            let rest = String(member.dropFirst(d.count + 1))
            return to.isEmpty ? rest : to + "/" + rest
        }
    }
}

/// The members an archive (or a merged deb tree) contributes, with their
/// payload paths.
struct PackSelection: Equatable {
    struct Item: Equatable { var entry: PackArchiveEntry; var dest: String }
    var items: [Item]
    var selectedBytes: Int64 { items.reduce(0) { $0 + ($1.entry.kind == .file ? $1.entry.size : 0) } }
}

enum PackListingRules {
    #if os(macOS)
    static let foldCase = true
    #else
    static let foldCase = false
    #endif

    /// Structural rules over every member (selected or not), then the
    /// selection and its size bound. `totalBound`: the most bytes the whole
    /// archive may expand to (its pinned peak); `selectedBound`: 1.25 ×
    /// installedBytes.
    static func check(_ entries: [PackArchiveEntry], rules: [PackExtractRule],
                      totalBound: Int64, selectedBound: Int64) throws -> PackSelection {
        try structural(entries, totalBound: totalBound)
        return try select(entries, rules: rules, selectedBound: selectedBound)
    }

    static func structural(_ entries: [PackArchiveEntry], totalBound: Int64) throws {
        var seen = Set<String>()
        var links = Set<String>()
        var regular = Set<String>()
        var total: Int64 = 0
        for e in entries {
            if let p = PackArchivePath.problem(e.path) { throw PackArchiveViolation(member: e.path, reason: p) }
            let key = PackArchivePath.collisionKey(e.path, foldCase: foldCase)
            guard seen.insert(key).inserted else {
                throw PackArchiveViolation(member: e.path, reason: foldCase ? "duplicate member (names differing only in case collide on macOS)" : "duplicate member")
            }
            switch e.kind {
            case .file:
                guard e.size >= 0 else { throw PackArchiveViolation(member: e.path, reason: "negative size") }
                total += e.size
                regular.insert(key)
            case .dir: break
            case .symlink:
                links.insert(key)
            case .hardlink:
                guard let t = e.linkTarget, PackArchivePath.problem(t) == nil else {
                    throw PackArchiveViolation(member: e.path, reason: "hard link to an unsafe path")
                }
                guard regular.contains(PackArchivePath.collisionKey(t, foldCase: foldCase)) else {
                    throw PackArchiveViolation(member: e.path, reason: "hard link to \(t), which is not an earlier regular file of the archive")
                }
            case .device: throw PackArchiveViolation(member: e.path, reason: "device node")
            case .fifo: throw PackArchiveViolation(member: e.path, reason: "FIFO")
            case .socket: throw PackArchiveViolation(member: e.path, reason: "socket")
            case .other(let t): throw PackArchiveViolation(member: e.path, reason: "unsupported member type \(t)")
            }
            if e.mode & 0o6000 != 0, e.kind == .file {
                // Recorded, not rejected: extraction never restores set-id
                // bits for a non-root user, and the walk clears any left.
            }
            if total > totalBound {
                throw PackArchiveViolation(member: e.path, reason: "the archive expands beyond \(totalBound) bytes (its pinned peak)")
            }
        }
        // No member may sit below a link: extraction would write through it.
        for e in entries {
            var prefix = ""
            for part in e.path.split(separator: "/").dropLast() {
                prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
                if links.contains(PackArchivePath.collisionKey(prefix, foldCase: foldCase)) {
                    throw PackArchiveViolation(member: e.path, reason: "member below the link \(prefix)")
                }
            }
        }
    }

    static func select(_ entries: [PackArchiveEntry], rules: [PackExtractRule], selectedBound: Int64) throws -> PackSelection {
        var items: [PackSelection.Item] = []
        var dests = Set<String>()
        var used = Array(repeating: false, count: rules.count)
        for e in entries {
            var dest: String?
            for (i, r) in rules.enumerated() {
                guard let d = r.destination(of: e.path) else { continue }
                guard dest == nil else { throw PackArchiveViolation(member: e.path, reason: "selected by two extract entries") }
                dest = d
                used[i] = true
            }
            guard let dest else { continue }
            if dest.isEmpty {
                // A directory rule's own folder mapped onto the payload root.
                guard e.kind == .dir else { throw PackArchiveViolation(member: e.path, reason: "only a directory can map onto the payload root") }
                continue
            }
            guard dests.insert(PackArchivePath.collisionKey(dest, foldCase: foldCase)).inserted else {
                throw PackArchiveViolation(member: e.path, reason: "two members map to \(dest)")
            }
            items.append(.init(entry: e, dest: dest))
        }
        // Selected links resolve inside the PAYLOAD (their placed locations),
        // through every other selected link.
        var links: [String: String] = [:]
        for it in items where it.entry.kind == .symlink {
            if let t = it.entry.linkTarget { links[PackArchivePath.collisionKey(it.dest, foldCase: foldCase)] = t }
        }
        for it in items where it.entry.kind == .symlink {
            guard let t = it.entry.linkTarget else { continue }
            guard PackArchivePath.linkStaysInside(member: it.dest, target: t, links: links, foldCase: foldCase) else {
                throw PackArchiveViolation(member: it.entry.path, reason: "symlink to \(t) leaves the payload")
            }
        }
        for (i, r) in rules.enumerated() where !used[i] {
            if case .skipDeb = r.form { continue }
            throw PackArchiveViolation(member: nil, reason: "extract entry \(r.raw.from) matches no member (the upstream layout changed)")
        }
        let sel = PackSelection(items: items)
        if sel.selectedBytes > selectedBound {
            throw PackArchiveViolation(member: nil, reason: "the selected members total \(sel.selectedBytes) bytes, above the bound \(selectedBound) (1.25 × installedBytes)")
        }
        return sel
    }
}

// MARK: - tar (ustar, pax, GNU long names)

/// Reads a tar stream from a file descriptor (usually a decompressor's
/// stdout), returning its members. Data blocks are skipped, never stored.
/// Stops with a violation when the declared sizes pass `maxBytes`.
struct PackTarReader {
    private let fd: Int32
    private var buffer = [UInt8]()
    private var start = 0
    private(set) var consumed: Int64 = 0

    init(fd: Int32) { self.fd = fd }

    private mutating func fill(_ n: Int) throws -> Bool {
        while buffer.count - start < n {
            if start > 0 && start == buffer.count { buffer.removeAll(keepingCapacity: true); start = 0 }
            var chunk = [UInt8](repeating: 0, count: 1 << 16)
            let r = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if r < 0 {
                if errno == EINTR { continue }
                throw PackArchiveViolation(member: nil, reason: "could not read the archive stream: \(String(cString: strerror(errno)))")
            }
            if r == 0 { return false }
            if start > 0 { buffer.removeFirst(start); start = 0 }
            buffer.append(contentsOf: chunk[0..<r])
        }
        return true
    }

    private mutating func take(_ n: Int) throws -> ArraySlice<UInt8>? {
        guard try fill(n) else { return nil }
        let s = buffer[start..<(start + n)]
        start += n
        consumed += Int64(n)
        return s
    }

    private mutating func skip(_ n: Int64) throws {
        var left = n
        while left > 0 {
            let step = Int(min(left, 1 << 16))
            guard try take(step) != nil else { throw PackArchiveViolation(member: nil, reason: "the archive ends inside a member") }
            left -= Int64(step)
        }
    }

    private static func padded(_ n: Int64) -> Int64 { (n + 511) / 512 * 512 }

    private static func cString(_ s: ArraySlice<UInt8>) -> [UInt8] {
        Array(s.prefix { $0 != 0 })
    }

    private static func string(_ bytes: [UInt8]) throws -> String {
        guard let s = String(bytes: bytes, encoding: .utf8) else {
            throw PackArchiveViolation(member: nil, reason: "a member name is not valid UTF-8")
        }
        return s
    }

    static func number(_ field: ArraySlice<UInt8>) -> Int64? {
        guard let first = field.first else { return nil }
        if first & 0x80 != 0 {
            // base-256 (GNU): big-endian, the top bit is a marker.
            guard first & 0x40 == 0 else { return nil }  // negative
            var v: Int64 = Int64(first & 0x3f)
            for b in field.dropFirst() {
                guard v < (Int64.max >> 8) else { return nil }
                v = (v << 8) | Int64(b)
            }
            return v
        }
        var v: Int64 = 0
        var any = false
        for b in field {
            if b == 0 || b == 0x20 { if any { break } else { continue } }
            guard b >= 0x30 && b <= 0x37, v < (Int64.max >> 3) else { return nil }
            v = v * 8 + Int64(b - 0x30)
            any = true
        }
        return any ? v : 0
    }

    private static func checksumOK(_ h: ArraySlice<UInt8>) -> Bool {
        guard let stored = number(h[(h.startIndex + 148)..<(h.startIndex + 156)]) else { return false }
        var unsigned: Int64 = 0
        var signed: Int64 = 0
        for (i, b) in h.enumerated() {
            let v = (i >= 148 && i < 156) ? UInt8(0x20) : b
            unsigned += Int64(v)
            signed += Int64(Int8(bitPattern: v))
        }
        return stored == unsigned || stored == signed
    }

    /// pax records: "<len> <key>=<value>\n".
    static func paxRecords(_ data: [UInt8]) throws -> [String: String] {
        var out: [String: String] = [:]
        var i = 0
        while i < data.count {
            guard let sp = data[i...].firstIndex(of: 0x20), let len = Int(String(decoding: data[i..<sp], as: UTF8.self)),
                  len > 0, i + len <= data.count, data[i + len - 1] == 0x0a else {
                throw PackArchiveViolation(member: nil, reason: "malformed pax header")
            }
            let rec = data[(sp + 1)..<(i + len - 1)]
            guard let eq = rec.firstIndex(of: 0x3d) else { throw PackArchiveViolation(member: nil, reason: "malformed pax record") }
            out[String(decoding: rec[rec.startIndex..<eq], as: UTF8.self)] = try string(Array(rec[(eq + 1)...]))
            i += len
        }
        return out
    }

    mutating func list(maxBytes: Int64, maxEntries: Int = 500_000) throws -> [PackArchiveEntry] {
        var out: [PackArchiveEntry] = []
        var declared: Int64 = 0
        var pax: [String: String] = [:]
        var longName: String?
        var longLink: String?
        var sawEnd = false
        while true {
            guard let h = try take(512) else { break }
            if h.allSatisfy({ $0 == 0 }) { sawEnd = true; break }
            guard Self.checksumOK(h) else { throw PackArchiveViolation(member: nil, reason: "a tar header fails its checksum") }
            let b = h.startIndex
            let magic = Array(h[(b + 257)..<(b + 263)])
            let ustar = magic == Array("ustar\u{0}".utf8)
            var name = try Self.string(Self.cString(h[b..<(b + 100)]))
            if ustar {
                let prefix = try Self.string(Self.cString(h[(b + 345)..<(b + 500)]))
                if !prefix.isEmpty { name = prefix + "/" + name }
            }
            guard let size = Self.number(h[(b + 124)..<(b + 136)]), size >= 0 else {
                throw PackArchiveViolation(member: name, reason: "unreadable size field")
            }
            let mode = UInt32(truncatingIfNeeded: Self.number(h[(b + 100)..<(b + 108)]) ?? 0)
            let type = h[b + 156]
            let rawLink = try Self.string(Self.cString(h[(b + 157)..<(b + 257)]))
            switch type {
            case UInt8(ascii: "x"), UInt8(ascii: "g"), UInt8(ascii: "L"), UInt8(ascii: "K"):
                guard size <= 1 << 20 else { throw PackArchiveViolation(member: nil, reason: "oversized extended header") }
                guard let data = try take(Int(Self.padded(size))) else { throw PackArchiveViolation(member: nil, reason: "the archive ends inside a header") }
                let body = Array(data.prefix(Int(size)))
                switch type {
                case UInt8(ascii: "x"): pax = try Self.paxRecords(body)
                case UInt8(ascii: "L"): longName = try Self.string(Self.cString(body[...]))
                case UInt8(ascii: "K"): longLink = try Self.string(Self.cString(body[...]))
                default: _ = try Self.paxRecords(body)   // global: checked, not applied
                }
                continue
            default: break
            }
            if let p = pax["path"] { name = p } else if let l = longName { name = l }
            var linkTarget = rawLink
            if let p = pax["linkpath"] { linkTarget = p } else if let l = longLink { linkTarget = l }
            var effectiveSize = size
            if let s = pax["size"] {
                guard let v = Int64(s), v >= 0 else { throw PackArchiveViolation(member: name, reason: "malformed pax size") }
                effectiveSize = v
            }
            pax = [:]; longName = nil; longLink = nil
            let kind: PackArchiveEntry.Kind
            var hasData = false
            switch type {
            case 0, UInt8(ascii: "0"), UInt8(ascii: "7"): kind = .file; hasData = true
            case UInt8(ascii: "1"): kind = .hardlink
            case UInt8(ascii: "2"): kind = .symlink
            case UInt8(ascii: "3"), UInt8(ascii: "4"): kind = .device
            case UInt8(ascii: "5"): kind = .dir
            case UInt8(ascii: "6"): kind = .fifo
            default: kind = .other(String(UnicodeScalar(type))); hasData = true
            }
            if !hasData && effectiveSize != 0 {
                throw PackArchiveViolation(member: name, reason: "a link, directory or device entry carries data")
            }
            let normalised = PackArchivePath.normalise(name)
            if let n = normalised {
                var target: String?
                switch kind {
                case .symlink: target = linkTarget
                case .hardlink: target = PackArchivePath.normalise(linkTarget) ?? ""
                default: target = nil
                }
                out.append(PackArchiveEntry(path: n, kind: kind, size: kind == .file ? effectiveSize : 0, mode: mode & 0o7777, linkTarget: target))
                guard out.count <= maxEntries else { throw PackArchiveViolation(member: nil, reason: "more than \(maxEntries) members") }
            } else if kind != .dir {
                throw PackArchiveViolation(member: name, reason: "a non-directory entry names the archive root")
            }
            if hasData {
                declared += effectiveSize
                guard declared <= maxBytes else {
                    throw PackArchiveViolation(member: name, reason: "the archive expands beyond \(maxBytes) bytes (its pinned peak)")
                }
                try skip(Self.padded(effectiveSize))
            }
        }
        guard sawEnd else { throw PackArchiveViolation(member: nil, reason: "the tar stream ends without its end-of-archive block") }
        return out
    }
}

// MARK: - zip (central directory)

enum PackZipReader {
    static func list(_ url: URL, maxEntries: Int = 500_000) throws -> [PackArchiveEntry] {
        guard let fh = try? FileHandle(forReadingFrom: url) else { throw PackArchiveViolation(member: nil, reason: "cannot open the zip file") }
        defer { try? fh.close() }
        let fileSize = Int64(try fh.seekToEnd())
        func read(_ off: Int64, _ n: Int) throws -> [UInt8] {
            guard off >= 0, n >= 0, off + Int64(n) <= fileSize else { throw PackArchiveViolation(member: nil, reason: "a zip record points outside the file") }
            try fh.seek(toOffset: UInt64(off))
            let d = fh.readData(ofLength: n)
            guard d.count == n else { throw PackArchiveViolation(member: nil, reason: "short read in the zip file") }
            return [UInt8](d)
        }
        func u16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func u32(_ b: [UInt8], _ i: Int) -> Int64 { Int64(u16(b, i)) | Int64(u16(b, i + 2)) << 16 }
        func u64(_ b: [UInt8], _ i: Int) -> Int64 {
            let lo = UInt64(u32(b, i)), hi = UInt64(u32(b, i + 4))
            return Int64(truncatingIfNeeded: lo | hi << 32)
        }
        // End of central directory: last 22 + up to 65535 comment bytes.
        let tailLen = Int(min(fileSize, 22 + 65_535))
        let tail = try read(fileSize - Int64(tailLen), tailLen)
        guard tailLen >= 22, let eocd = stride(from: tailLen - 22, through: 0, by: -1).first(where: {
            tail[$0] == 0x50 && tail[$0 + 1] == 0x4b && tail[$0 + 2] == 0x05 && tail[$0 + 3] == 0x06
        }) else { throw PackArchiveViolation(member: nil, reason: "not a zip file (no end-of-central-directory record)") }
        guard u16(tail, eocd + 4) == 0, u16(tail, eocd + 6) == 0 else { throw PackArchiveViolation(member: nil, reason: "multi-disk zip") }
        var count = Int64(u16(tail, eocd + 10))
        var cdSize = u32(tail, eocd + 12)
        var cdOffset = u32(tail, eocd + 16)
        if count == 0xffff || cdSize == 0xffff_ffff || cdOffset == 0xffff_ffff {
            let locAt = fileSize - Int64(tailLen) + Int64(eocd) - 20
            let loc = try read(locAt, 20)
            guard u32(loc, 0) == 0x0706_4b50 else { throw PackArchiveViolation(member: nil, reason: "zip64 locator missing") }
            let z = try read(u64(loc, 8), 56)
            guard u32(z, 0) == 0x0606_4b50 else { throw PackArchiveViolation(member: nil, reason: "zip64 end record missing") }
            count = u64(z, 32); cdSize = u64(z, 40); cdOffset = u64(z, 48)
        }
        guard count >= 0, count <= Int64(maxEntries), cdSize >= 0, cdSize <= 256 << 20 else {
            throw PackArchiveViolation(member: nil, reason: "implausible zip central directory")
        }
        let cd = try read(cdOffset, Int(cdSize))
        var out: [PackArchiveEntry] = []
        var i = 0
        for _ in 0..<count {
            guard i + 46 <= cd.count, u32(cd, i) == 0x0201_4b50 else { throw PackArchiveViolation(member: nil, reason: "corrupt zip central directory") }
            let madeBy = u16(cd, i + 4)
            let flags = u16(cd, i + 8)
            let method = u16(cd, i + 10)
            var csize = u32(cd, i + 20)
            var usize = u32(cd, i + 24)
            let nlen = u16(cd, i + 28), xlen = u16(cd, i + 30), clen = u16(cd, i + 32)
            let ext = u32(cd, i + 38)
            var local = u32(cd, i + 42)
            guard i + 46 + nlen + xlen + clen <= cd.count else { throw PackArchiveViolation(member: nil, reason: "corrupt zip central directory") }
            let nameBytes = Array(cd[(i + 46)..<(i + 46 + nlen)])
            // zip64 extra field
            var x = i + 46 + nlen
            let xEnd = x + xlen
            while x + 4 <= xEnd {
                let id = u16(cd, x), len = u16(cd, x + 2)
                guard x + 4 + len <= xEnd else { throw PackArchiveViolation(member: nil, reason: "corrupt zip extra field") }
                if id == 0x0001 {
                    var p = x + 4
                    if usize == 0xffff_ffff, p + 8 <= x + 4 + len { usize = u64(cd, p); p += 8 }
                    if csize == 0xffff_ffff, p + 8 <= x + 4 + len { csize = u64(cd, p); p += 8 }
                    if local == 0xffff_ffff, p + 8 <= x + 4 + len { local = u64(cd, p); p += 8 }
                }
                x += 4 + len
            }
            i += 46 + nlen + xlen + clen
            guard flags & 1 == 0 else { throw PackArchiveViolation(member: nil, reason: "encrypted zip member") }
            let name: String
            if flags & 0x800 != 0 {
                guard let s = String(bytes: nameBytes, encoding: .utf8) else { throw PackArchiveViolation(member: nil, reason: "a member name is not valid UTF-8") }
                name = s
            } else {
                guard nameBytes.allSatisfy({ $0 < 0x80 }) else {
                    throw PackArchiveViolation(member: nil, reason: "a member name is neither ASCII nor flagged UTF-8")
                }
                name = String(decoding: nameBytes, as: UTF8.self)
            }
            let unixMode = (madeBy >> 8) == 3 ? UInt32(truncatingIfNeeded: ext >> 16) : 0
            let fmt = unixMode & 0o170000
            var kind: PackArchiveEntry.Kind
            switch fmt {
            case 0: kind = name.hasSuffix("/") ? .dir : .file
            case 0o100000: kind = .file
            case 0o040000: kind = .dir
            case 0o120000: kind = .symlink
            case 0o010000: kind = .fifo
            case 0o020000, 0o060000: kind = .device
            case 0o140000: kind = .socket
            default: kind = .other(String(fmt, radix: 8))
            }
            if name.hasSuffix("/") && kind == .file { kind = .dir }
            guard let normalised = PackArchivePath.normalise(name) else {
                if kind == .dir { continue }
                throw PackArchiveViolation(member: name, reason: "a non-directory entry names the archive root")
            }
            var target: String?
            if kind == .symlink {
                guard usize <= 4096 else { throw PackArchiveViolation(member: normalised, reason: "oversized link target") }
                if method == 0 && csize == usize {
                    let lh = try read(local, 30)
                    guard u32(lh, 0) == 0x0403_4b50 else { throw PackArchiveViolation(member: normalised, reason: "corrupt local header") }
                    let dataAt = local + 30 + Int64(u16(lh, 26)) + Int64(u16(lh, 28))
                    guard let t = String(bytes: try read(dataAt, Int(usize)), encoding: .utf8) else {
                        throw PackArchiveViolation(member: normalised, reason: "link target is not UTF-8")
                    }
                    target = t
                }
            }
            out.append(PackArchiveEntry(path: normalised, kind: kind, size: kind == .file ? usize : 0,
                                        mode: unixMode & 0o7777, linkTarget: target))
        }
        return out
    }
}

// MARK: - ar (deb)

enum PackArReader {
    struct Member: Equatable { var name: String; var offset: Int64; var size: Int64 }

    static func members(_ url: URL) throws -> [Member] {
        guard let fh = try? FileHandle(forReadingFrom: url) else { throw PackArchiveViolation(member: nil, reason: "cannot open the deb") }
        defer { try? fh.close() }
        let total = Int64(try fh.seekToEnd())
        try fh.seek(toOffset: 0)
        guard fh.readData(ofLength: 8) == Data("!<arch>\n".utf8) else { throw PackArchiveViolation(member: nil, reason: "not an ar archive") }
        var off: Int64 = 8
        var out: [Member] = []
        while off < total {
            if off % 2 == 1 { off += 1; if off >= total { break } }
            try fh.seek(toOffset: UInt64(off))
            let h = [UInt8](fh.readData(ofLength: 60))
            guard h.count == 60, h[58] == 0x60, h[59] == 0x0a else { throw PackArchiveViolation(member: nil, reason: "corrupt ar header") }
            var name = String(decoding: h[0..<16], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if name.hasSuffix("/") { name.removeLast() }
            guard let size = Int64(String(decoding: h[48..<58], as: UTF8.self).trimmingCharacters(in: .whitespaces)), size >= 0,
                  off + 60 + size <= total else { throw PackArchiveViolation(member: name, reason: "corrupt ar member size") }
            out.append(Member(name: name, offset: off + 60, size: size))
            off += 60 + size
            guard out.count <= 64 else { throw PackArchiveViolation(member: nil, reason: "too many ar members") }
        }
        return out
    }

    /// The single `data.tar.{gz,xz}` member; control archives (maintainer
    /// scripts) are never extracted.
    static func dataMember(_ members: [Member]) throws -> (member: Member, compression: String) {
        let data = members.filter { $0.name.hasPrefix("data.tar") }
        guard data.count == 1, let m = data.first else { throw PackArchiveViolation(member: nil, reason: "the deb does not have exactly one data archive") }
        switch m.name {
        case "data.tar.xz": return (m, "xz")
        case "data.tar.gz": return (m, "gz")
        default: throw PackArchiveViolation(member: m.name, reason: "unsupported deb data compression")
        }
    }

    static func copy(_ m: Member, from url: URL, to dest: URL) throws {
        guard let inH = try? FileHandle(forReadingFrom: url) else { throw PackArchiveViolation(member: m.name, reason: "cannot reopen the deb") }
        defer { try? inH.close() }
        FileManager.default.createFile(atPath: dest.path, contents: nil, attributes: [.posixPermissions: 0o600])
        guard let outH = try? FileHandle(forWritingTo: dest) else { throw PackStoreError("cannot write \(dest.lastPathComponent)") }
        defer { try? outH.close() }
        try inH.seek(toOffset: UInt64(m.offset))
        var left = m.size
        while left > 0 {
            let d = inH.readData(ofLength: Int(min(left, 1 << 20)))
            guard !d.isEmpty else { throw PackArchiveViolation(member: m.name, reason: "the deb ends inside a member") }
            try outH.write(contentsOf: d)
            left -= Int64(d.count)
        }
    }
}
