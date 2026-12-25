import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// §7 What a server writes is read in order, and a server that ends by itself
/// leaves nothing running in this process.
///
/// A language server's long answer arrives in many pieces. Read out of order,
/// the framing breaks and the client ends a healthy server.
///
/// Nobody calls `shutdown` for a server that ended, so each pipe reader has to
/// stop on its own at the end of its pipe. One that stays is called again at
/// once: two whole processor cores for one dead server, for as long as its
/// client is kept (seen on 2026-12-21 after a language server ended).
extension MCPLifecycleSelftest {
    /// Processor seconds in a half-second window that still count as quiet.
    private static let quiet = 0.1

    static func checkServerReaders(python: String, _ check: (String, Bool, String) -> Void) async throws {
        try await busyLanguageServer(python: python, check)
        try await endedLanguageServer(check)
        try await endedMCPServer(check)
    }

    /// One large write, the way a server sends a long answer. Written in small
    /// pieces the same bytes are rarely read out of order.
    private static func busyLanguageServer(python: String, _ check: (String, Bool, String) -> Void) async throws {
        let source = """
        import json, sys, time
        frames = []
        for i in range(1500):
            body = json.dumps({"jsonrpc": "2.0", "method": "window/logMessage",
                               "params": {"type": 3, "message": "x" * 5000 + " %d" % i}}).encode()
            frames.append(b"Content-Length: %d\\r\\n\\r\\n" % len(body) + body)
        sys.stdout.buffer.write(b"".join(frames))
        sys.stdout.buffer.flush()
        time.sleep(60)
        """
        // The client keeps the last 200 lines of its log. Four servers in a
        // row, because one alone is now and then read in order by luck.
        var read: [Int] = [], alive = true
        for _ in 0..<4 where alive {
            let client = LSPClient(executable: python, arguments: ["-c", source])
            try await client.start()
            func numbers() async -> [Int] {
                await client.currentLogMessages().compactMap { $0.split(separator: " ").last.flatMap { Int($0) } }
            }
            _ = await eventually(within: 20) {
                if await numbers().last == 1499 { return true }
                return !(await client.isAlive)
            }
            read = await numbers()
            alive = await client.isAlive && read == Array(1300..<1500)
            await client.terminateNow()
        }
        check("7.1 [language server] 1,500 messages written at once are read in order", read == Array(1300..<1500),
              "\(read.count) kept, the last is \(read.last.map(String.init) ?? "none")")
        check("7.2 [language server] and the client does not end the server over it", alive, "")
    }

    private static func endedLanguageServer(_ check: (String, Bool, String) -> Void) async throws {
        let body = #"{"jsonrpc":"2.0","method":"window/logMessage","params":{"type":3,"message":"last words"}}"#
        let frame = "Content-Length: \(body.utf8.count)\r\n\r\n" + body
        let client = LSPClient(executable: "/bin/sh", arguments: ["-c", "printf %s \"$1\"; echo done >&2", "sh", frame])
        try await client.start()
        let ended = await eventually { !(await client.isAlive) }
        let read = await eventually { await client.currentLogMessages().contains { $0.hasSuffix("last words") } }
        let used = await quietestWindow()
        check("7.3 [language server] the client knows that its server ended", ended, "")
        check("7.4 [language server] what it wrote just before it ended was read", read, "")
        check("7.5 [language server] nothing keeps running for it afterwards", used < quiet,
              "at least \(used) s of processor time in every half second")
    }

    private static func endedMCPServer(_ check: (String, Bool, String) -> Void) async throws {
        let line = #"{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"last words"}}"#
        let config = MCPServerConfig(name: "ended", command: "/bin/sh",
                                     arguments: ["-c", "printf '%s\\n' \"$1\"; echo done >&2", "sh", line])
        let client = MCPClient(config: config, resolvedEnvironment: ProcessInfo.processInfo.environment)
        try await client.start()
        let ended = await eventually { !(await client.isAlive) }
        let read = await eventually { await client.currentLogMessages().contains { $0.hasSuffix("last words") } }
        let used = await quietestWindow()
        check("7.6 [MCP server] the client knows that its server ended", ended, "")
        check("7.7 [MCP server] what it wrote just before it ended was read", read, "")
        check("7.8 [MCP server] nothing keeps running for it afterwards", used < quiet,
              "at least \(used) s of processor time in every half second")
        await client.shutdown()
    }

    private static func eventually(within seconds: Double = 5, _ condition: () async -> Bool) async -> Bool {
        let by = Date().addingTimeInterval(seconds)
        while Date() < by {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return await condition()
    }

    /// The least processor time this process used in any of six half-second
    /// windows in which the test only waits; stops at the first quiet one. A
    /// reader that loops is busy in all of them.
    private static func quietestWindow() async -> Double {
        var least = Double.infinity
        for _ in 0..<6 where least >= quiet {
            let start = processorSeconds()
            try? await Task.sleep(nanoseconds: 500_000_000)
            least = min(least, processorSeconds() - start)
        }
        return least
    }

    private static func processorSeconds() -> Double {
        var usage = rusage()
        #if canImport(Glibc)
        getrusage(Int32(RUSAGE_SELF.rawValue), &usage)
        #else
        getrusage(RUSAGE_SELF, &usage)
        #endif
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}
