import ArgumentParser
import BrigliaLink
import Foundation
import NIOCore
import NIOPosix
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The simulator's files, in one directory the caller names (never one of
/// Briglia's roots): `device.key`, the link's `app-link.json`, and one
/// `chat-<assistant>.json` per assistant. Every write is atomic, owner-only
/// and durable when it returns; a file that is there and cannot be read is
/// never taken for an absent one.
final class PhoneSimFileStore: PhoneSimStore {
    struct Storage: LinkStorage {
        let directory: URL

        func load(_ file: LinkFile) -> LinkStored {
            switch PhoneSimFileStore.read(directory.appendingPathComponent(file.rawValue)) {
            case .absent: return .absent
            case .value(let bytes): return .bytes(bytes)
            case .unreadable: return .unreadable
            }
        }

        mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws {
            try PrivateStorage.writeAtomicallyPhased(Data(bytes), to: directory.appendingPathComponent(file.rawValue), mode: 0o600)
        }
    }

    struct Damaged: Error {}

    let directory: URL

    init(directory: URL) throws {
        self.directory = directory
        try PrivateStorage.ensureDirectory(directory)
    }

    var linkStorage: any LinkStorage { Storage(directory: directory) }

    static func read(_ url: URL) -> PhoneSimStored<[UInt8]> {
        var information = stat()
        if lstat(url.path, &information) != 0 { return errno == ENOENT ? .absent : .unreadable }
        guard let data = try? Data(contentsOf: url) else { return .unreadable }
        return .value(Array(data))
    }

    private var keyFile: URL { directory.appendingPathComponent("device.key") }

    private func chatFile(_ assistant: String) -> URL {
        directory.appendingPathComponent("chat-\(assistant).json")
    }

    func loadKey() -> PhoneSimStored<LinkSecretKey> {
        switch PhoneSimFileStore.read(keyFile) {
        case .absent: return .absent
        case .unreadable: return .unreadable
        case .value(let bytes):
            let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let key = try? LinkSecretKey(hex: text) else { return .unreadable }
            return .value(key)
        }
    }

    func saveKey(_ key: LinkSecretKey) throws {
        try PrivateStorage.writeAtomicallyPhased(Data(LinkHex.encode(key.secretBytes()).utf8), to: keyFile, mode: 0o600)
    }

    func chat(of assistant: String) -> PhoneSimStored<[PhoneSimEntry]> {
        guard LinkHex.decode(assistant)?.count == 32 else { return .unreadable }
        switch PhoneSimFileStore.read(chatFile(assistant)) {
        case .absent: return .absent
        case .unreadable: return .unreadable
        case .value(let bytes):
            guard let rows = (try? LinkJSON.parse(bytes: bytes, maximumBytes: 64 << 20))?.arrayValue else { return .unreadable }
            var entries: [PhoneSimEntry] = []
            for row in rows {
                guard let members = row.members, members.count == 3,
                      let number = members.first(where: { LinkText.same($0.name, "n") })?.value.integerValue,
                      let role = members.first(where: { LinkText.same($0.name, "role") })?.value.stringValue,
                      let text = members.first(where: { LinkText.same($0.name, "text") })?.value.stringValue else { return .unreadable }
                entries.append(PhoneSimEntry(number: number, role: role, text: text))
            }
            return .value(entries)
        }
    }

    func storeEntry(_ entry: PhoneSimEntry, assistant: String) throws {
        var entries: [PhoneSimEntry]
        switch chat(of: assistant) {
        case .absent: entries = []
        case .value(let stored): entries = stored
        case .unreadable: throw Damaged()
        }
        guard !entries.contains(where: { $0.number == entry.number }) else { return }
        entries.append(entry)
        entries.sort { $0.number < $1.number }
        let rows = entries.map { LinkJSON.object([.init("n", .integer($0.number)), .init("role", .string($0.role)), .init("text", .string($0.text))]) }
        try PrivateStorage.writeAtomicallyPhased(Data(LinkJSON.array(rows).encoded().utf8), to: chatFile(assistant), mode: 0o600)
    }

    func eraseChat(of assistant: String) throws {
        guard LinkHex.decode(assistant)?.count == 32 else { throw Damaged() }
        let path = chatFile(assistant).path
        if unlink(path) != 0, errno != ENOENT { throw Damaged() }
        try PrivateStorage.fsyncDirectory(directory.path)
    }
}

/// Lines for the tools' standard output: one JSON object each.
enum PhoneToolOutput {
    static func line(_ event: String, _ members: [LinkJSON.Member] = []) {
        print(LinkJSON.object([.init("event", .string(event))] + members).encoded())
        fflush(stdout)
    }

    static func refuseWithoutSwitch(_ tool: String) throws {
        guard PhoneExperiment.isEnabled() else {
            FileHandle.standardError.write(Data("\(tool) is part of the experimental phone channel: set \(PhoneExperiment.key)=1\n".utf8))
            throw ExitCode(2)
        }
    }

    /// The lines of standard input, as they come.
    static func inputLines() -> AsyncStream<String> {
        AsyncStream { continuation in
            let reader = Thread {
                while let line = readLine(strippingNewline: true) { continuation.yield(line) }
                continuation.finish()
            }
            reader.start()
        }
    }
}

/// `briglia __phone-sim`: a command-line phone on BrigliaLink (phone
/// channel stage S4, plan §14.1). It keeps its files in `--state`, reads
/// one command per line from standard input and prints one JSON object per
/// event:
///
///     pair <pairing code>     say <text>      request <control message JSON>
///     session                 forget          status        chat        quit
///
/// A text, a request or "forget" has three outcomes, and each is printed
/// as what it is: taken (no line of its own; `unpaired` for "forget"),
/// refused (`error`), or not known yet (`unknown`: the save reported a
/// failure and the file could not be read back; nothing must be asked
/// again for it, and a `determined` line says later what became of it).
///
/// It dials `ws://` relays on the loopback interface only (the fake
/// relay). A pairing code that names `wss://` relays is refused unless
/// `--live` is given.
struct PhoneSimCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__phone-sim",
        abstract: "Internal: a command-line phone for the experimental phone channel.",
        shouldDisplay: false
    )

    @Option(name: .long, help: .hidden) var state: String
    @Option(name: .long, help: .hidden) var name: String = "Simulator"
    @Flag(name: .long, help: .hidden) var live = false
    @Option(name: .long, help: .hidden) var tickMilliseconds: Int64 = 1_000
    @Option(name: .long, help: .hidden) var sessionSpacing: Int64 = 5
    @Flag(name: .long, help: .hidden) var testTiming = false

    func run() async throws {
        try PhoneToolOutput.refuseWithoutSwitch("__phone-sim")
        let store: PhoneSimFileStore
        do {
            store = try PhoneSimFileStore(directory: URL(fileURLWithPath: state, isDirectory: true))
        } catch {
            FileHandle.standardError.write(Data("the state directory cannot be used: \(error)\n".utf8))
            throw ExitCode(1)
        }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        var configuration = PhoneSimulator.Configuration()
        configuration.deviceName = name
        configuration.allowLive = live
        configuration.tickMilliseconds = tickMilliseconds
        configuration.sessionSpacing = sessionSpacing
        if testTiming { configuration.timing = .forTests }
        let simulator = PhoneSimulator(store: store, loop: group.next(), clock: PhoneLinkClock(), configuration: configuration) { report in
            PhoneSimCommand.print(report)
        }
        await simulator.start()
        await status(simulator, event: "started")
        for await line in PhoneToolOutput.inputLines() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let word = trimmed.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
            let rest = trimmed.dropFirst(word.count).trimmingCharacters(in: .whitespaces)
            do {
                switch word {
                case "": continue
                case "pair": try await simulator.pair(payload: rest)
                case "say": try await simulator.say(rest)
                case "request": try await simulator.request(try ControlMessage(content: rest))
                case "session": await simulator.openSession()
                case "forget":
                    switch await simulator.forget() {
                    case .ended: break
                    case .unchanged: PhoneToolOutput.line("error", [.init("what", .string("not forgotten: the pairing is as it was"))])
                    case .undetermined: PhoneToolOutput.line("unknown", [.init("what", .string("forget")), .init("why", .string(PhoneSimCommand.unknown))])
                    case .unreadable: PhoneToolOutput.line("error", [.init("what", .string(PhoneSimCommand.unreadable))])
                    }
                case "status": await status(simulator, event: "status")
                case "chat":
                    let assistant = await simulator.snapshot().assistant ?? ""
                    if case .value(let entries) = store.chat(of: assistant) {
                        for entry in entries { PhoneSimCommand.print(.shown(entry), event: "stored") }
                    }
                    PhoneToolOutput.line("chat-end")
                case "quit":
                    await simulator.stop()
                    try? await group.shutdownGracefully()
                    return
                default:
                    PhoneToolOutput.line("error", [.init("what", .string("unknown command"))])
                }
            } catch PhoneSimulator.Failure.undetermined {
                // Not an error and not a refusal.
                PhoneToolOutput.line("unknown", [.init("what", .string(word)), .init("why", .string(PhoneSimCommand.unknown))])
            } catch PhoneSimulator.Failure.unreadable {
                PhoneToolOutput.line("error", [.init("what", .string(PhoneSimCommand.unreadable))])
            } catch {
                PhoneToolOutput.line("error", [.init("what", .string("\(error)"))])
            }
        }
        await simulator.stop()
        try? await group.shutdownGracefully()
    }

    static let unknown = "the save reported a failure and the file cannot be read back: not known yet whether it was taken; do not ask again, the outcome is reported"
    static let unreadable = "the phone's files cannot be read: nothing was done; ask again later"

    private func status(_ simulator: PhoneSimulator, event: String) async {
        let snapshot = await simulator.snapshot()
        PhoneToolOutput.line(event, [
            .init("phase", .string("\(snapshot.phase)")), .init("reconciled", .bool(snapshot.reconciled)),
            .init("stored", .integer(snapshot.storedThrough)), .init("unanswered", .integer(Int64(snapshot.unanswered))),
            .init("relays", .integer(Int64(snapshot.relaysUp))), .init("sessions", .integer(Int64(snapshot.sessions))),
            .init("erase", .bool(snapshot.mustErase)), .init("indeterminate", .bool(snapshot.indeterminate)),
            // Whether this process runs with the blob network guard on.
            .init("blobGuard", .bool(BlobHTTP.networkGuard)),
        ])
    }

    static func print(_ report: PhoneSimulator.Report, event: String? = nil) {
        switch report {
        case .paired: PhoneToolOutput.line("paired")
        case .unpaired: PhoneToolOutput.line("unpaired")
        case .shown(let entry):
            PhoneToolOutput.line(event ?? "show", [
                .init("n", .integer(entry.number)), .init("role", .string(entry.role)), .init("text", .string(entry.text)),
            ])
        case .outcome(let itemID, let state, let ok, let code, let text):
            var members: [LinkJSON.Member] = [.init("id", .string(itemID)), .init("state", .string(state))]
            if let ok { members.append(.init("ok", .bool(ok))) }
            if let code { members.append(.init("code", .string(code))) }
            if let text { members.append(.init("text", .string(text))) }
            PhoneToolOutput.line("outcome", members)
        case .erased(let assistant): PhoneToolOutput.line("erased", [.init("assistant", .string(assistant))])
        case .lost(let through): PhoneToolOutput.line("lost", [.init("through", .integer(through))])
        case .notice(let text): PhoneToolOutput.line("notice", [.init("message", .string(text))])
        case .connectivity(let up): PhoneToolOutput.line("relays", [.init("up", .integer(Int64(up)))])
        case .session(let count): PhoneToolOutput.line("session", [.init("count", .integer(Int64(count)))])
        case .problem(let what): PhoneToolOutput.line("problem", [.init("what", .string(what))])
        case .determined(let operation, let taken):
            var members: [LinkJSON.Member]
            switch operation {
            case .text(let text): members = [.init("what", .string("say")), .init("text", .string(text))]
            case .request(let id): members = [.init("what", .string("request")), .init("id", .string(id))]
            case .forget: members = [.init("what", .string("forget"))]
            }
            members.append(.init("taken", .bool(taken)))
            PhoneToolOutput.line("determined", members)
        case .relays(let set): PhoneToolOutput.line("relay_set", [.init("set", .array(set.map { .string($0) }))])
        }
    }
}

/// `briglia __phone-relay`: the fake relay as a process, on the loopback
/// interface, for trying the phone channel by hand and for later stages'
/// fixtures. It stores gift wraps in memory until it ends; it ends when
/// its standard input does.
struct PhoneRelayCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__phone-relay",
        abstract: "Internal: a fake relay on the loopback interface for the experimental phone channel.",
        shouldDisplay: false
    )

    @Option(name: .long, help: .hidden) var port: Int = 0
    @Flag(name: .long, help: .hidden) var requireAuth = false

    func run() async throws {
        try PhoneToolOutput.refuseWithoutSwitch("__phone-relay")
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let server = try FakeRelayServer(loop: group.next(), clock: PhoneLinkClock())
        do {
            try await server.start(port: port)
        } catch {
            FileHandle.standardError.write(Data("cannot listen on 127.0.0.1:\(port): \(error)\n".utf8))
            throw ExitCode(1)
        }
        if requireAuth { _ = await server.withRelay { $0.faults.requireAuth = true } }
        PhoneToolOutput.line("listening", [.init("address", .string(await server.address()))])
        for await line in PhoneToolOutput.inputLines() {
            if line.trimmingCharacters(in: .whitespaces) == "quit" { break }
            if line.trimmingCharacters(in: .whitespaces) == "status" {
                let stats = await server.currentStats()
                let stored = await server.withRelay { $0.storedCount } ?? 0
                PhoneToolOutput.line("status", [
                    .init("open", .integer(Int64(stats.open))), .init("connections", .integer(Int64(stats.connections))),
                    .init("stored", .integer(Int64(stored))),
                ])
            }
        }
        await server.stop()
        try? await group.shutdownGracefully()
    }
}
