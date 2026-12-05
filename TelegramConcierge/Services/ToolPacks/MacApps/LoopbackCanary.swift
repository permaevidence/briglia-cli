import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// A loopback TCP (minimal HTTP) and UDP listener that counts every
/// connection and datagram it receives. Used by the local isolation
/// self-tests (§26.4 item 2) and their positive controls, and by selftests.
/// Binds 127.0.0.1 only, on ports the kernel picks; never a public address.
final class LoopbackCanary {
    let tcpPort: UInt16
    let udpPort: UInt16
    private let tcpFd: Int32
    private let udpFd: Int32
    private let lock = NSLock()
    private var tcpAccepts = 0
    private var udpPackets = 0
    private var requestLines: [String] = []
    private var stopped = false
    private let group = DispatchGroup()
    /// The body served for every request (a fixture file, a stylesheet…).
    var body = Data("/* canary */".utf8)
    var contentType = "text/plain"

    struct Counts: Equatable { var tcpAccepts: Int; var udpPackets: Int; var requests: [String] }

    init() throws {
        func bound(_ type: Int32) throws -> (Int32, UInt16) {
            let fd = socket(AF_INET, type, 0)
            guard fd >= 0 else { throw PackStoreError("canary socket: \(String(cString: strerror(errno)))") }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var addr = sockaddr_in()
            #if os(macOS)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard ok == 0 else { close(fd); throw PackStoreError("canary bind: \(String(cString: strerror(errno)))") }
            var out = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &out) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            return (fd, UInt16(bigEndian: out.sin_port))
        }
        (tcpFd, tcpPort) = try bound(SOCK_STREAM)
        do { (udpFd, udpPort) = try bound(SOCK_DGRAM) } catch { close(tcpFd); throw error }
        guard listen(tcpFd, 64) == 0 else { close(tcpFd); close(udpFd); throw PackStoreError("canary listen failed") }
        start()
    }

    private func start() {
        let t = Thread { [weak self] in self?.acceptLoop() }
        let u = Thread { [weak self] in self?.udpLoop() }
        group.enter(); group.enter()
        t.start(); u.start()
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func waitReadable(_ fd: Int32, ms: Int32) -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&p, 1, ms) > 0 && (p.revents & Int16(POLLIN)) != 0
    }

    private func acceptLoop() {
        defer { group.leave() }
        while !isStopped {
            guard waitReadable(tcpFd, ms: 100) else { continue }
            let c = accept(tcpFd, nil, nil)
            guard c >= 0 else { continue }
            lock.lock(); tcpAccepts += 1; lock.unlock()
            serve(c)
        }
    }

    private func serve(_ c: Int32) {
        defer { close(c) }
        var buf = [UInt8](repeating: 0, count: 4096)
        var got = 0
        if waitReadable(c, ms: 2000) { got = max(0, recv(c, &buf, buf.count, 0)) }
        let text = String(decoding: buf[0..<got], as: UTF8.self)
        if let line = text.components(separatedBy: "\r\n").first, !line.isEmpty {
            lock.lock(); requestLines.append(line); lock.unlock()
        }
        let header = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        let reply = Data(header.utf8) + body
        reply.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = send(c, raw.baseAddress! + off, raw.count - off, 0)
                if n <= 0 { break }
                off += n
            }
        }
    }

    private func udpLoop() {
        defer { group.leave() }
        var buf = [UInt8](repeating: 0, count: 2048)
        while !isStopped {
            guard waitReadable(udpFd, ms: 100) else { continue }
            if recv(udpFd, &buf, buf.count, 0) >= 0 { lock.lock(); udpPackets += 1; lock.unlock() }
        }
    }

    var counts: Counts {
        lock.lock(); defer { lock.unlock() }
        return Counts(tcpAccepts: tcpAccepts, udpPackets: udpPackets, requests: requestLines)
    }

    func reset() {
        lock.lock(); tcpAccepts = 0; udpPackets = 0; requestLines = []; lock.unlock()
    }

    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        lock.unlock()
        _ = group.wait(timeout: .now() + 3)
        close(tcpFd); close(udpFd)
    }

    deinit { stop() }
}
