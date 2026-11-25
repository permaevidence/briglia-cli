import BrigliaLink
import Foundation
import NIOCore
import NIOPosix
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// A child process of this binary (`__phone-sim`, `__phone-relay`) with
/// its standard input and the JSON lines of its standard output.
final class TransportChild: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let lock = NSLock()
    private var buffer: [UInt8] = []
    private var parsed: [LinkJSON] = []
    private var errorBytes: [UInt8] = []

    /// `roots`: a directory for the child's XDG roots (it must stay empty).
    init(_ arguments: [String], enabled: Bool, roots: URL) {
        process.executableURL = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("BRIGLIA_") && !$0.key.hasPrefix("ADA_") }
        environment["XDG_CONFIG_HOME"] = roots.appendingPathComponent("config").path
        environment["XDG_DATA_HOME"] = roots.appendingPathComponent("data").path
        if enabled { environment[PhoneExperiment.key] = "1" }
        // (Codex S10 round 1, note 13.) The network guard is kept: a child
        // of a selftest is guarded as the selftest is.
        if BlobHTTP.networkGuard || ProcessInfo.processInfo.environment["BRIGLIA_BLOB_GUARD"] == "1" { environment["BRIGLIA_BLOB_GUARD"] = "1" }
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
    }

    func start() -> Bool {
        guard (try? process.run()) != nil else { return false }
        let out = output.fileHandleForReading
        Thread { [weak self] in
            while true {
                let data = out.availableData
                if data.isEmpty { break }
                self?.take(Array(data))
            }
        }.start()
        let err = errors.fileHandleForReading
        Thread { [weak self] in
            while true {
                let data = err.availableData
                if data.isEmpty { break }
                self?.lock.lock()
                self?.errorBytes += Array(data)
                self?.lock.unlock()
            }
        }.start()
        return true
    }

    private func take(_ bytes: [UInt8]) {
        lock.lock()
        defer { lock.unlock() }
        buffer += bytes
        while let end = buffer.firstIndex(of: 0x0a) {
            let line = Array(buffer[..<end])
            buffer.removeSubrange(...end)
            if let value = try? LinkJSON.parse(bytes: line, maximumBytes: 1 << 20) { parsed.append(value) }
        }
    }

    var lines: [LinkJSON] { lock.lock(); defer { lock.unlock() }; return parsed }
    var errorText: String { lock.lock(); defer { lock.unlock() }; return String(decoding: errorBytes, as: UTF8.self) }

    func send(_ line: String) {
        try? input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
    }

    /// The lines of an event, in order.
    func events(_ name: String) -> [LinkJSON] {
        lines.filter { $0.member("event")?.stringValue == name }
    }

    func has(_ name: String, where matches: (LinkJSON) -> Bool = { _ in true }) -> Bool {
        events(name).contains(where: matches)
    }

    /// Asks for the status and returns the answer.
    func status() async -> LinkJSON? {
        let before = events("status").count
        send("status")
        guard await transportEventually(10, { self.events("status").count > before }) else { return nil }
        return events("status").last
    }

    /// SIGKILL: the process gets no chance to save anything.
    func killNow() {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }

    /// Closes the child's standard input and waits for it to end.
    func finish() async -> Int32? {
        try? input.fileHandleForWriting.close()
        guard await transportEventually(15, { !self.process.isRunning }) else {
            killNow()
            return nil
        }
        return process.terminationStatus
    }

    func waitForExit() async -> Int32? {
        guard await transportEventually(15, { !self.process.isRunning }) else {
            killNow()
            return nil
        }
        return process.terminationStatus
    }
}

extension PhoneTransportSelftest {
    static func filesUnder(_ directory: URL) -> [String] {
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return walker.compactMap { $0 as? URL }.filter { !$0.hasDirectoryPath }.map { $0.path }
    }

    static func mode(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    static func simChecks(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-phone-transport-\(UUID().uuidString)", isDirectory: true)
        let roots = scratch.appendingPathComponent("roots", isDirectory: true)
        let state = scratch.appendingPathComponent("phone", isDirectory: true)
        try? FileManager.default.createDirectory(at: roots, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let simulator = ["__phone-sim", "--state", state.path, "--tick-milliseconds", "40", "--session-spacing", "0", "--test-timing"]

        // The switch.
        let dark = TransportChild(simulator, enabled: false, roots: roots)
        let darkStarted = dark.start()
        let darkExit = await dark.waitForExit()
        log.check("PM1 without BRIGLIA_EXPERIMENTAL_PHONE=1 the simulator refuses: exit 2, no state directory, no output",
                  darkStarted && darkExit == 2 && !FileManager.default.fileExists(atPath: state.path) && dark.lines.isEmpty
                    && dark.errorText.contains(PhoneExperiment.key), "\(String(describing: darkExit)) \(dark.errorText)")
        let darkRelay = TransportChild(["__phone-relay"], enabled: false, roots: roots)
        _ = darkRelay.start()
        let darkRelayExit = await darkRelay.waitForExit()
        log.check("PM2 and so does the fake relay tool", darkRelayExit == 2 && darkRelay.lines.isEmpty)

        // A simulator process pairs and chats through the relays.
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 2)
        let child = TransportChild(simulator, enabled: true, roots: roots)
        let started = child.start()
        let ready = await transportEventually { child.has("started") { $0.member("phase")?.stringValue == "unpaired" } }
        let code = await world.assistant.pairingCode(relays: world.addresses) ?? ""
        child.send("pair " + code)
        let paired = await transportEventually { child.has("paired") }
        let reconciled = await transportEventually { await child.status()?.member("reconciled") == .bool(true) }
        log.check("PM3 `briglia __phone-sim` starts unpaired, takes a pairing code and pairs with the assistant through the relays",
                  started && ready && paired && reconciled, "\(child.lines.map { $0.encoded() }.suffix(4)) \(child.errorText)")
        let guarded = BlobHTTP.networkGuard && child.has("started") { $0.member("blobGuard") == .bool(true) }
        log.check("PM3g the simulator process runs with the network guard on, as this selftest does (it says so when it starts)",
                  guarded, "\(child.lines.first { $0.member("event")?.stringValue == "started" }?.encoded() ?? "-") guard here \(BlobHTTP.networkGuard)")
        child.send("say hello from a process")
        await world.assistant.post("hello, process")
        let chatted = await transportEventually {
            world.stores.texts == ["hello from a process"] && child.has("outcome") { $0.member("state")?.stringValue == "message" }
                && child.has("show") { $0.member("text")?.stringValue == "hello, process" && $0.member("n")?.integerValue == 1 }
        }
        log.check("PM4 it exchanges texts with the assistant: each side has the other's, once", chatted,
                  "\(world.stores.texts) \(child.lines.map { $0.encoded() }.suffix(4))")

        // Killed with an item unanswered, started again.
        await world.relaysDown()
        _ = await transportEventually { await child.status()?.member("relays")?.integerValue == 0 }
        child.send("say typed before the kill")
        let queued = await transportEventually { await child.status()?.member("unanswered")?.integerValue == 1 }
        child.killNow()
        let second = TransportChild(simulator, enabled: true, roots: roots)
        _ = second.start()
        let resumed = await transportEventually {
            second.has("started") { $0.member("phase")?.stringValue == "paired" && $0.member("unanswered")?.integerValue == 1 }
        }
        await world.relaysUp()
        let delivered = await transportEventually { world.stores.texts == ["hello from a process", "typed before the kill"] }
        let answered = await transportEventually { await second.status()?.member("unanswered")?.integerValue == 0 }
        await transportPause(0.4)
        log.check("PM5 a simulator killed with an unanswered item finds it in its files; started again it delivers it, once",
                  queued && resumed && delivered && answered && world.stores.texts.count == 2,
                  "\(world.stores.texts) \(second.lines.map { $0.encoded() }.suffix(3))")
        second.send("chat")
        let kept = await transportEventually { second.has("chat-end") }
        log.check("PM6 the chat it stored before the kill is still there", kept && second.events("stored").map { $0.member("text")?.stringValue } == ["hello, process"])

        let names = (try? FileManager.default.contentsOfDirectory(atPath: state.path))?.sorted() ?? []
        let modes = names.map { mode(state.appendingPathComponent($0)) }
        log.check("PM7 its files are in the state directory only, owner-only; nothing was created under the roots it was given",
                  names.count == 3 && names.contains("app-link.json") && names.contains("device.key") && names.contains { $0.hasPrefix("chat-") }
                    && modes.allSatisfy { $0 == 0o600 } && mode(state) == 0o700 && filesUnder(roots).isEmpty, "\(names) \(modes) \(filesUnder(roots))")
        let exit = await second.finish()
        log.check("PM8 it ends when its input ends: exit 0", exit == 0, "\(String(describing: exit))")

        // The pairing without its key.
        try? FileManager.default.removeItem(at: state.appendingPathComponent("device.key"))
        let keyless = TransportChild(simulator, enabled: true, roots: roots)
        _ = keyless.start()
        let missing = await transportEventually { keyless.has("problem") { $0.member("what")?.stringValue?.contains("device key") == true } }
        await transportPause(0.5)
        let idle = await keyless.status()
        _ = await keyless.finish()
        log.check("PM8b a paired simulator whose device key is gone says so and dials nothing; it makes no new key by itself",
                  missing && idle?.member("relays")?.integerValue == 0 && idle?.member("sessions")?.integerValue == 0
                    && !FileManager.default.fileExists(atPath: state.appendingPathComponent("device.key").path), "\(keyless.lines.map { $0.encoded() })")

        // A pairing code that names a wss:// relay. (The address is a
        // loopback one where nobody listens: whatever this check finds,
        // nothing leaves the machine.)
        let elsewhere = scratch.appendingPathComponent("elsewhere", isDirectory: true)
        var entropy = SystemEntropy()
        let offer = try? PairingOffer(
            assistant: world.stores.secret.publicKey, relays: ["wss://127.0.0.1:1"], secret: entropy.nextBytes(PairingOffer.secretBytes), name: "Bree",
            expiresAt: world.clock.now().seconds + 300)
        let network = TransportChild(["__phone-sim", "--state", elsewhere.path], enabled: true, roots: roots)
        _ = network.start()
        _ = await transportEventually { network.has("started") }
        network.send("pair " + ((try? offer?.payload()) ?? ""))
        let refused = await transportEventually { network.has("error") { $0.member("what")?.stringValue?.contains("liveRelay") == true } }
        let afterRefusal = await network.status()
        log.check("PM9 a pairing code that names a wss:// relay is refused without --live: no key is made, nothing is dialled, the phone stays unpaired",
                  offer != nil && refused && afterRefusal?.member("phase")?.stringValue == "unpaired" && afterRefusal?.member("relays")?.integerValue == 0
                    && !FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("device.key").path), "\(network.lines.map { $0.encoded() })")
        _ = await network.finish()

        // A link file that is there and cannot be read.
        let damaged = scratch.appendingPathComponent("damaged", isDirectory: true)
        try? FileManager.default.createDirectory(at: damaged.appendingPathComponent("app-link.json"), withIntermediateDirectories: true)
        let paused = TransportChild(["__phone-sim", "--state", damaged.path], enabled: true, roots: roots)
        _ = paused.start()
        let noticed = await transportEventually { paused.has("problem") && paused.has("started") { $0.member("phase")?.stringValue == "paused" } }
        paused.send("say into the void")
        paused.send("forget")
        let refusedSay = await transportEventually { paused.has("error") }
        _ = await paused.finish()
        var isDirectory: ObjCBool = false
        let still = FileManager.default.fileExists(atPath: damaged.appendingPathComponent("app-link.json").path, isDirectory: &isDirectory)
        log.check("PM10 a link file that is there and cannot be read is never taken for an empty one: the simulator is paused and writes nothing",
                  noticed && refusedSay && still && isDirectory.boolValue
                    && (try? FileManager.default.contentsOfDirectory(atPath: damaged.path)) == ["app-link.json"], "\(paused.lines.map { $0.encoded() })")

        // The fake relay as a process.
        let relay = TransportChild(["__phone-relay"], enabled: true, roots: roots)
        _ = relay.start()
        let listening = await transportEventually { relay.has("listening") }
        let address = relay.events("listening").first?.member("address")?.stringValue ?? ""
        var served = false
        if let endpoint = try? RelayEndpoint(loopback: address) {
            let probe = TransportLineProbe(endpoint, group.next())
            probe.start()
            _ = await transportEventually { probe.ups == 1 }
            _ = await probe.transmit(request)
            served = await transportEventually { probe.texts.contains(#"["EOSE","bl"]"#) }
            await probe.stop()
        }
        relay.send("quit")
        let relayExit = await relay.waitForExit()
        log.check("PM11 `briglia __phone-relay` listens on 127.0.0.1, serves a subscription, and ends on quit",
                  listening && address.hasPrefix("ws://127.0.0.1:") && served && relayExit == 0, "\(address) \(String(describing: relayExit))")
        log.check("PM12 none of the tools created anything under the roots they were given", filesUnder(roots).isEmpty, "\(filesUnder(roots))")
        await world.stop()
    }
}
