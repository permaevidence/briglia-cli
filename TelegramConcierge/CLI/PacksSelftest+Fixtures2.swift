import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Archive writers for the installer checks (M1b): exact bytes, including hostile ones

enum PacksTar {
    struct Member {
        var name: String
        var type: Character = "0"
        var data = Data()
        var mode: UInt32 = 0o644
        var link = ""
        var pax: [String: String] = [:]
        static func file(_ n: String, _ s: String, mode: UInt32 = 0o644) -> Member { Member(name: n, data: Data(s.utf8), mode: mode) }
        static func dir(_ n: String) -> Member { Member(name: n, type: "5", mode: 0o755) }
        static func symlink(_ n: String, _ t: String) -> Member { Member(name: n, type: "2", mode: 0o777, link: t) }
    }

    static func octal(_ v: Int, _ width: Int) -> [UInt8] {
        let s = String(v, radix: 8)
        return Array(String(repeating: "0", count: max(0, width - 1 - s.count)) + s).map { UInt8($0.asciiValue!) } + [0]
    }

    static func header(name: String, type: Character, size: Int, mode: UInt32, link: String) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 512)
        func put(_ bytes: [UInt8], _ at: Int, _ max: Int) { for (i, b) in bytes.prefix(max).enumerated() { h[at + i] = b } }
        put(Array(name.utf8), 0, 100)
        put(octal(Int(mode), 8), 100, 8)
        put(octal(0, 8), 108, 8); put(octal(0, 8), 116, 8)
        put(octal(size, 12), 124, 12)
        put(octal(1_700_000_000, 12), 136, 12)
        h[156] = UInt8(type.asciiValue!)
        put(Array(link.utf8), 157, 100)
        put(Array("ustar\u{0}00".utf8), 257, 8)
        for i in 148..<156 { h[i] = 0x20 }
        let sum = h.reduce(0) { $0 + Int($1) }
        put(octal(sum, 7) + [0x20], 148, 8)
        return h
    }

    static func pad(_ d: inout [UInt8]) { while d.count % 512 != 0 { d.append(0) } }

    static func paxRecord(_ k: String, _ v: String) -> String {
        let body = " \(k)=\(v)\n"
        var len = body.utf8.count + 1
        while "\(len)".count + body.utf8.count != len { len = "\(len)".count + body.utf8.count }
        return "\(len)\(body)"
    }

    static func build(_ members: [Member]) -> Data {
        var out = [UInt8]()
        for m in members {
            var pax = m.pax
            var name = m.name
            if name.utf8.count > 100 { pax["path"] = name; name = String(name.suffix(90)) }
            if !pax.isEmpty {
                let body = Array(pax.keys.sorted().map { paxRecord($0, pax[$0]!) }.joined().utf8)
                out += header(name: "PaxHeader", type: "x", size: body.count, mode: 0o644, link: "")
                out += body; pad(&out)
            }
            // Data is written for any type that carries some (hostile cases too).
            out += header(name: name, type: m.type, size: m.data.count, mode: m.mode, link: m.link)
            if !m.data.isEmpty { out += [UInt8](m.data); pad(&out) }
        }
        out += [UInt8](repeating: 0, count: 1024)
        return Data(out)
    }

    static func gzip(_ d: Data) throws -> Data {
        guard let gz = PackTool.gzip.path else { throw PackStoreError("gzip missing") }
        return try PacksRun.pipe(gz, ["-c", "-n"], input: d)
    }

    static func tgz(_ members: [Member]) throws -> Data { try gzip(build(members)) }
}

enum PacksZip {
    struct Member {
        var name: String
        var data = Data()
        var mode: UInt32 = 0o100644
        static func file(_ n: String, _ s: String, mode: UInt32 = 0o100644) -> Member { Member(name: n, data: Data(s.utf8), mode: mode) }
        static func symlink(_ n: String, _ t: String) -> Member { Member(name: n, data: Data(t.utf8), mode: 0o120777) }
        static func dir(_ n: String) -> Member { Member(name: n.hasSuffix("/") ? n : n + "/", mode: 0o040755) }
    }

    static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }
    static func crc32(_ d: Data) -> UInt32 { ~d.reduce(UInt32.max) { crcTable[Int(($0 ^ UInt32($1)) & 0xff)] ^ ($0 >> 8) } }

    static func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xff), UInt8((v >> 8) & 0xff)] }
    static func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8(v >> 24)] }

    /// Stored (uncompressed) members, made on Unix.
    static func build(_ members: [Member]) -> Data {
        var out = [UInt8](), cd = [UInt8]()
        for m in members {
            let name = Array(m.name.utf8)
            let crc = crc32(m.data)
            let offset = UInt32(out.count)
            out += ([le32(0x0403_4b50), le16(10), le16(0x800), le16(0), le16(0), le16(0x21)] as [[UInt8]]).flatMap { $0 }
            out += ([le32(crc), le32(UInt32(m.data.count)), le32(UInt32(m.data.count)), le16(name.count), le16(0), name, [UInt8](m.data)] as [[UInt8]]).flatMap { $0 }
            cd += ([le32(0x0201_4b50), le16(3 << 8 | 20), le16(10), le16(0x800), le16(0), le16(0), le16(0x21)] as [[UInt8]]).flatMap { $0 }
            cd += ([le32(crc), le32(UInt32(m.data.count)), le32(UInt32(m.data.count)), le16(name.count), le16(0), le16(0)] as [[UInt8]]).flatMap { $0 }
            cd += ([le16(0), le16(0), le32(m.mode << 16), le32(offset), name] as [[UInt8]]).flatMap { $0 }
        }
        let cdOffset = out.count
        out += cd
        out += ([le32(0x0605_4b50), le16(0), le16(0), le16(members.count), le16(members.count)] as [[UInt8]]).flatMap { $0 }
        out += ([le32(UInt32(cd.count)), le32(UInt32(cdOffset)), le16(0)] as [[UInt8]]).flatMap { $0 }
        return Data(out)
    }
}

enum PacksDeb {
    static func ar(_ members: [(String, Data)]) -> Data {
        var out = [UInt8]("!<arch>\n".utf8)
        for (name, data) in members {
            func field(_ s: String, _ w: Int) -> [UInt8] { Array((s + String(repeating: " ", count: max(0, w - s.count))).utf8.prefix(w)) }
            out += ([field(name + "/", 16), field("0", 12), field("0", 6), field("0", 6), field("100644", 8), field("\(data.count)", 10), [0x60, 0x0a]] as [[UInt8]]).flatMap { $0 }
            out += [UInt8](data)
            if data.count % 2 == 1 { out.append(0x0a) }
        }
        return Data(out)
    }

    /// A deb whose data archive is gzip (xz is absent on macOS; Linux debs
    /// use xz, which the reader handles the same way).
    static func deb(_ data: [PacksTar.Member]) throws -> Data {
        let control = try PacksTar.tgz([.file("control", "Package: fixture\n"), .file("postinst", "#!/bin/sh\nexit 1\n", mode: 0o755)])
        return ar([("debian-binary", Data("2.0\n".utf8)), ("control.tar.gz", control), ("data.tar.gz", try PacksTar.tgz(data))])
    }
}

enum PacksRun {
    /// Runs a tool with stdin bytes; returns stdout (test fixtures only).
    static func pipe(_ exe: String, _ args: [String], input: Data) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let i = Pipe(), o = Pipe()
        p.standardInput = i; p.standardOutput = o; p.standardError = FileHandle.nullDevice
        try p.run()
        let box = PackDataBox()
        let t = Thread { box.data = o.fileHandleForReading.readDataToEndOfFile() }
        t.start()
        try i.fileHandleForWriting.write(contentsOf: input)
        try i.fileHandleForWriting.close()
        p.waitUntilExit()
        while !box.finished { usleep(5_000) }
        guard p.terminationStatus == 0 else { throw PackStoreError("\(exe) exited \(p.terminationStatus)") }
        return box.data
    }

    @discardableResult
    static func run(_ exe: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// A process as the leader of its own new group (posix_spawn).
    static func spawnGroup(_ argv: [String]) -> Int32? {
        var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cargs.append(nil)
        defer { for c in cargs { free(c) } }
        #if os(Linux)
        var attr = posix_spawnattr_t()
        #else
        var attr: posix_spawnattr_t? = nil
        #endif
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setpgroup(&attr, 0)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        var pid: pid_t = 0
        guard posix_spawn(&pid, argv[0], nil, &attr, cargs, environ) == 0 else { return nil }
        return pid
    }
}

// MARK: - Loopback HTTP server (never anything but 127.0.0.1)

final class PacksHTTPServer: @unchecked Sendable {
    struct Route {
        var body = Data()
        var status = 200
        var contentType = "application/octet-stream"
        /// nil: the body's length; -1: no Content-Length (close-delimited).
        var declaredLength: Int? = nil
        var redirect: String? = nil
        /// The first N requests get `failStatus`.
        var failFirst = 0
        var failStatus = 503
        /// Bytes per write and pause between writes (slow downloads).
        var chunk = 1 << 16
        var pauseMicros: useconds_t = 0
        /// A silent-drop network (fresh-Mac gate F1): the request is read
        /// and nothing is ever answered, or only the headers are.
        var silent = false
        var silentAfterHeaders = false
        /// A pause before anything is answered (first byte late).
        var delayMicros: useconds_t = 0
    }

    private let lock = NSLock()
    private var routes: [String: Route] = [:]
    private var hitCount: [String: Int] = [:]
    private var fd: Int32 = -1
    private(set) var port: UInt16 = 0
    private var stopped = false

    init?() {
        signal(SIGPIPE, SIG_IGN)
        #if os(Linux)
        fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0, listen(fd, 64) == 0 else { close(fd); return nil }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        port = UInt16(bigEndian: bound.sin_port)
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    func set(_ path: String, _ r: Route) { lock.lock(); routes[path] = r; lock.unlock() }
    func hits(_ path: String) -> Int { lock.lock(); defer { lock.unlock() }; return hitCount[path] ?? 0 }
    func url(_ path: String) -> String { "http://127.0.0.1:\(port)\(path)" }

    func stop() { lock.lock(); stopped = true; lock.unlock(); shutdown(fd, Int32(SHUT_RDWR)); close(fd) }

    private func acceptLoop() {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 { lock.lock(); let s = stopped; lock.unlock(); if s { return }; if errno == EINTR { continue }; return }
            #if os(macOS)
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            #endif
            Thread.detachNewThread { [self] in serve(c) }
        }
    }

    private func send(_ c: Int32, _ d: Data) -> Bool {
        d.withUnsafeBytes { p in
            var off = 0
            while off < p.count {
                #if os(Linux)
                let n = Glibc.send(c, p.baseAddress! + off, p.count - off, Int32(MSG_NOSIGNAL))
                #else
                let n = Darwin.send(c, p.baseAddress! + off, p.count - off, 0)
                #endif
                if n <= 0 { if errno == EINTR { continue }; return false }
                off += n
            }
            return true
        }
    }

    /// Keeps the connection open without sending, until the client closes
    /// it or the server stops (at most 10 minutes).
    private func holdSilently(_ c: Int32) {
        var buf = [UInt8](repeating: 0, count: 1024)
        for _ in 0..<6000 {
            lock.lock(); let s = stopped; lock.unlock()
            if s { return }
            var pfd = pollfd(fd: c, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 100) > 0 {
                if recv(c, &buf, buf.count, 0) <= 0 { return }
            }
        }
    }

    private func serve(_ c: Int32) {
        defer { close(c) }
        var req = [UInt8]()
        var buf = [UInt8](repeating: 0, count: 4096)
        while !req.contains(0x0a) || !String(decoding: req, as: UTF8.self).contains("\r\n\r\n") {
            let n = recv(c, &buf, buf.count, 0)
            if n <= 0 { return }
            req += buf[0..<n]
            if req.count > 65_536 { return }
        }
        let first = String(decoding: req, as: UTF8.self).split(separator: "\r\n").first ?? ""
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return }
        let path = String(parts[1])
        lock.lock()
        hitCount[path, default: 0] += 1
        let n = hitCount[path]!
        let route = routes[path]
        lock.unlock()
        guard let r = route else { _ = send(c, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)); return }
        if r.silent { holdSilently(c); return }
        if r.delayMicros > 0 { usleep(r.delayMicros) }
        if let to = r.redirect {
            _ = send(c, Data("HTTP/1.1 302 Found\r\nLocation: \(to)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)); return
        }
        if n <= r.failFirst {
            _ = send(c, Data("HTTP/1.1 \(r.failStatus) Failing\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)); return
        }
        var head = "HTTP/1.1 \(r.status) OK\r\nContent-Type: \(r.contentType)\r\nConnection: close\r\n"
        let declared = r.declaredLength ?? r.body.count
        if declared >= 0 { head += "Content-Length: \(declared)\r\n" }
        head += "\r\n"
        guard send(c, Data(head.utf8)) else { return }
        if r.silentAfterHeaders { holdSilently(c); return }
        var off = 0
        while off < r.body.count {
            let end = min(off + r.chunk, r.body.count)
            guard send(c, r.body.subdata(in: off..<end)) else { return }
            off = end
            if r.pauseMicros > 0 { usleep(r.pauseMicros) }
        }
    }
}
