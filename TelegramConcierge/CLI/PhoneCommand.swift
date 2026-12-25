import ArgumentParser
import Foundation

/// `briglia phone …` (phone channel, stage S6; shown in help since the
/// phone-menu plan): switch the phone app on or off, pair a phone, list the
/// phones, remove one, reset the phone link. Every phone action is done by
/// the running Briglia, which owns the phone link and its relay
/// connections; this command asks it over the owner socket (peer-UID
/// verified) and prints the answer. With no Briglia running there is
/// nothing to ask: the command says so. The switch is a setting
/// (PHONE_MENU_DEFAULT_ON_PLAN §3.5): `on`, `off` and `default` save it,
/// and the running owner's own answer says what it runs with.
struct PhoneCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "phone",
        abstract: "Pair and manage phones of the Briglia app"
    )

    @Argument(help: "on | off | default | status | pair | list | unpair <name or id> | reset | relays [list | add <wss URL> | remove <wss URL> | reset] | blobs [list | add <https URL> | remove <https URL> | reset] | push [show | set <https URL> | reset]")
    var action: String = "list"

    @Argument(help: "For unpair: the phone's name or id. For blobs: list, add, remove or reset, and the host's address")
    var phone: [String] = []

    @Flag(name: .long, help: "With unpair: also tell the phone to erase its chat when it is next online (for a lost phone; Briglia keeps trying for 30 days)")
    var erase = false

    @Flag(name: .long, help: "Skip confirmation for reset or for pairing a phone with an additional assistant")
    var yes = false

    @Flag(name: .long, help: "With pair: print the code and return at once, without waiting for the phone")
    var noWait = false

    static let notRunning = "Briglia is not running. Start it (briglia, or briglia menu), then try again: the running Briglia pairs and manages the phones."

    /// One request to the running Briglia; nil (after saying why) when it
    /// cannot be asked.
    static func ask(_ request: [String: Any], timeout: Double = 20) -> [String: Any]? {
        var body = request
        body["type"] = "phone"
        do {
            return try OwnerSocket.request(body, timeout: timeout)
        } catch OwnerSocket.Failure.unavailable {
            // Only a lock known to be free is "not running".
            switch PhoneOwner.liveness() {
            case .notRunning: print(notRunning)
            case let other: print(PhoneOwner.words(other))
            }
        } catch OwnerSocket.Failure.nack(let why) {
            // An off owner does not know the `phone` request; its own
            // `phone_switch` answer says why (never this process's guess).
            if why.contains("unknown request type") {
                switch PhoneOwner.ask() {
                case .state(let state): print(PhoneOwner.runningWords(state))
                case let other: print(PhoneOwner.words(other))
                }
            } else {
                print(why)
            }
        } catch {
            print("The running Briglia did not answer. Try again.")
        }
        return nil
    }

    static func phones(_ reply: [String: Any]) -> [(id: String, name: String, pairedAt: Double)] {
        let status = reply["status"] as? [String: Any] ?? [:]
        return (status["phones"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let id = entry["id"] as? String, let name = entry["name"] as? String else { return nil }
            return (id, name, (entry["paired_at"] as? NSNumber)?.doubleValue ?? 0)
        }
    }

    static func printList(_ reply: [String: Any]) {
        let status = reply["status"] as? [String: Any] ?? [:]
        if status["known"] as? Bool == false {
            print("The list of phones cannot be read right now. Try again in a moment.")
            return
        }
        let list = phones(reply)
        if list.isEmpty { print("No phone is paired. Pair one with: briglia phone pair") }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        for phone in list {
            print("\(phone.name)  (id \(phone.id))  paired \(formatter.string(from: Date(timeIntervalSince1970: phone.pairedAt)))")
        }
        if let owed = (status["erase_owed"] as? NSNumber)?.intValue, owed > 0 {
            print("\(owed) removed phone(s) will be told to erase their chat when next online (Briglia keeps trying for 30 days from the removal; a reset ends that).")
        }
    }

    func run() async throws {
        AdaCLI.prepareIO()
        switch action {
        case "on", "off", "default":
            try await Self.saveSwitch(action)
        case "status":
            let answer = PhoneOwner.ask()
            print(PhoneOwner.statusWords(answer))
            guard case .state(let state) = answer, PhoneOwner.runningOn(state) else { return }
            guard let reply = Self.ask(["action": "status"]) else { throw ExitCode(1) }
            Self.printList(reply)
        case "list":
            guard let reply = Self.ask(["action": "status"]) else { throw ExitCode(1) }
            Self.printList(reply)
        case "pair":
            try await pair()
        case "unpair":
            let word = phone.joined(separator: " ")
            guard !word.isEmpty else {
                print("Say which phone: briglia phone unpair <name or id> [--erase]")
                throw ExitCode(2)
            }
            guard let reply = Self.ask(["action": "unpair", "phone": word, "erase": erase]) else { throw ExitCode(1) }
            print(reply["message"] as? String ?? "")
            if reply["ok"] as? Bool != true { throw ExitCode(1) }
        case "reset":
            if !yes {
                print("Reset the phone link\(AssistantProfile.isDefault ? " for all assistants on this computer" : "")? Every phone is removed and has to be paired again, and each starts an empty chat.")
                print("A removed phone that has not been told to erase its chat yet will not be told after the reset.")
                print("Type yes to go on: ", terminator: "")
                guard readLine()?.trimmingCharacters(in: .whitespaces).lowercased() == "yes" else {
                    print("Nothing was changed.")
                    return
                }
            }
            guard let reply = Self.ask(["action": "reset"]) else { throw ExitCode(1) }
            print(reply["message"] as? String ?? "")
            if reply["ok"] as? Bool != true { throw ExitCode(1) }
        case "blobs":
            try Self.blobs(phone, directory: StoragePaths.dataRoot)
        case "relays":
            try Self.relays(phone)
        case "push":
            try Self.push(phone, directory: StoragePaths.dataRoot)
        default:
            print("Usage: briglia phone pair | list | unpair <name or id> [--erase] | reset | relays [list | add <url> | remove <url> | reset] | blobs [list | add <url> | remove <url> | reset] | push [show | set <url> | reset]")
            throw ExitCode(2)
        }
    }

    /// `briglia phone on|off|default`: saves the switch through the settings
    /// writer (the running owner's, or the offline one), then asks the owner
    /// what it runs with and says what a restart would change.
    @MainActor
    static func saveSwitch(_ verb: String) async throws {
        let value: Any = verb == "default" ? "default" : (verb == "on")
        let reply = await MenuSettings.apply(["phone_app": ["enabled": value]], checkpoint: {}, origin: "phone-command")
        guard reply["ok"] as? Bool == true else {
            let error = reply["error"] as? [String: Any]
            print("✖ Nothing was saved: \(error?["message"] as? String ?? reply["message"] as? String ?? "the setting could not be saved")")
            throw ExitCode(1)
        }
        print(PhoneOwner.afterSaveWords(saved: verb == "default" ? PhoneAppSwitch.defaultOn : verb == "on", answer: PhoneOwner.ask()))
    }

    /// `briglia phone relays …` (stage S11, plan §4.5, §12): the relays the
    /// assistant and its phones meet on. Done by the running Briglia: a
    /// change is announced to the paired phones on the old set, and the
    /// old addresses stay until each phone has it.
    static func relays(_ words: [String]) throws {
        let verb = words.first ?? "list"
        let needsAddress = verb == "add" || verb == "remove"
        guard ["list", "add", "remove", "reset"].contains(verb), words.count == (words.isEmpty ? 0 : (needsAddress ? 2 : 1)) else {
            print("Usage: briglia phone relays [list | add wss://relay.example.org | remove wss://relay.example.org | reset]")
            throw ExitCode(2)
        }
        var request: [String: Any] = ["action": "relays", "verb": verb]
        if words.count == 2 { request["address"] = words[1] }
        guard let reply = ask(request) else { throw ExitCode(1) }
        if verb != "list", let message = reply["message"] as? String { print(message) }
        let relays = reply["relays"] as? [String: Any] ?? [:]
        if relays["known"] as? Bool == false { print("The relay list cannot be read right now. Try again in a moment.") }
        let list = relays["list"] as? [String] ?? []
        print(relays["custom"] as? Bool == true ? "Your relays:" : "Relays (the default set):")
        for line in relayLines(list: list, health: relays["health"] as? [[String: Any]] ?? []) { print(line) }
        for kept in relays["kept"] as? [String] ?? [] { print("  \(kept): kept for phones that were told it") }
        if relays["pending"] as? Bool == true { print("The paired phones are being told the new list; the old relays stay until each phone has it.") }
        if reply["ok"] as? Bool != true { throw ExitCode(1) }
    }

    /// One line per listed relay with its health (0.2.76, follow-up 23).
    /// The list keeps the address as it was written, the relay set's health
    /// names it in canonical form: they are compared in that form, as
    /// doctor does.
    static func relayLines(list: [String], health: [[String: Any]]) -> [String] {
        list.map { address in
            let key = RelayEndpoint.canonicalText(address)
            let entry = health.first { ($0["address"] as? String).map(RelayEndpoint.canonicalText) == key }
            let up = entry.map { $0["up"] as? Bool == true ? "connected" : "not connected" } ?? "not dialled now"
            return "  \(address)  (\(up))"
        }
    }

    /// `briglia phone blobs …` (stage S10): the file hosts the assistant
    /// uploads the app chat's files to. The user's own hosts come first,
    /// then the default list. A file of this profile's data folder; the
    /// running Briglia reads it for every file it sends.
    static func blobs(_ words: [String], directory: URL) throws {
        let verb = words.first ?? "list"
        guard var own = PhoneBlobs.ownHosts(in: directory) else {
            print("The list of your file hosts (\(PhoneBlobs.hostsFileName)) cannot be read. Nothing was changed.")
            throw ExitCode(1)
        }
        switch verb {
        case "list":
            print(own.isEmpty ? "Your file hosts: none." : "Your file hosts (tried first):")
            for host in own { print("  \(host)") }
            print("Default file hosts:")
            for host in BlossomClient.defaultHosts { print("  \(host)") }
            return
        case "add", "remove":
            guard words.count == 2, let endpoint = try? BlobEndpoint(url: words[1]), endpoint.path == "/" else {
                print("Give the host's address, https only, without a path: briglia phone blobs \(verb) https://files.example.org")
                throw ExitCode(2)
            }
            if verb == "add" {
                guard !own.contains(endpoint.base) else { print("\(endpoint.base) is already in your list."); return }
                own.insert(endpoint.base, at: 0)
            } else {
                guard own.contains(endpoint.base) else { print("\(endpoint.base) is not in your list."); return }
                own.removeAll { $0 == endpoint.base }
            }
        case "reset":
            own = []
        default:
            print("Usage: briglia phone blobs [list | add <https URL> | remove <https URL> | reset]")
            throw ExitCode(2)
        }
        do {
            try PhoneBlobs.saveOwnHosts(own, in: directory)
        } catch {
            print("The list could not be saved: \(error.localizedDescription)")
            throw ExitCode(1)
        }
        print(own.isEmpty ? "Your file hosts: none (the default list is used)." : "Your file hosts: \(own.joined(separator: ", "))")
    }

    /// `briglia phone push …` (phone polish §2): where this computer sends
    /// the content-free wake-up pings. The release's Worker by default; the
    /// owner may name another one here (local configuration only: no phone
    /// request and no chat command sets it). A running Briglia reads it the
    /// next time its phone link starts.
    static func push(_ words: [String], directory: URL) throws {
        let verb = words.first ?? "show"
        func show() {
            let choice = PhoneDelivery.pushChoice(in: directory)
            print("Wake-up pings go to: \(choice.endpoint?.base ?? "nowhere") (\(choice.label))")
        }
        switch verb {
        case "show":
            guard words.count <= 1 else { break }
            show()
            return
        case "set":
            guard words.count == 2, let endpoint = PhoneDelivery.pushEndpoint(words[1]) else {
                print("Give the push service's address: https, a host name, no path, no port but 443. For example: briglia phone push set https://push.example.org")
                throw ExitCode(2)
            }
            do { try PhoneDelivery.savePushOverride(endpoint.base, in: directory) } catch {
                print("The setting could not be saved: \(error.localizedDescription)")
                throw ExitCode(1)
            }
            show()
            print("A running Briglia uses it from the next start of its phone link (restart Briglia to apply it now).")
            return
        case "reset":
            guard words.count == 1 else { break }
            do { try PhoneDelivery.savePushOverride(nil, in: directory) } catch {
                print("The setting could not be removed: \(error.localizedDescription)")
                throw ExitCode(1)
            }
            show()
            print("A running Briglia uses it from the next start of its phone link (restart Briglia to apply it now).")
            return
        default:
            break
        }
        print("Usage: briglia phone push [show | set <https URL> | reset]")
        throw ExitCode(2)
    }

    /// What the wait makes of the assistant's status.
    enum WaitVerdict: Equatable {
        /// This command's code is the open one.
        case waiting
        /// No code is open (it ran out, was used up or cancelled), or
        /// another surface made a newer code, which ended this one: a
        /// phone that appears from now on is not this command's.
        case ended
        /// A code is open and the assistant no longer knows its number (it
        /// recovered its phone link from its files, or was started again).
        /// Whether it is this command's cannot be told from here, so it is
        /// not said as "no longer valid".
        case untracked
    }

    static func waitVerdict(open: Bool, openSerial: Int, mine: Int) -> WaitVerdict {
        guard open else { return .ended }
        if openSerial == 0 { return .untracked }
        return openSerial == mine ? .waiting : .ended
    }

    /// What the wait says when the assistant lost track of which code is
    /// open (not an expiry and not a replacement: the code may still work).
    static let untrackedCodeWords =
        "This code is no longer tracked here. It may still work until its ten minutes are over; to be sure, run briglia phone pair again for a new one."

    static let pairingWarning = "Only pair with someone you trust. This assistant can read all messages in the shared room, including those addressed to other assistants. It may also be able to read files on this computer."

    /// Ask before taking the snapshot and making a code, including with
    /// --no-wait. Keep the warning off stdout for scripts that read the code.
    func beginPairing(
        isExtra: Bool = AssistantProfile.isExtra,
        read: () -> String? = { readLine() },
        write: (String) -> Void = { FileHandle.standardError.write(Data($0.utf8)) },
        request: ([String: Any]) -> [String: Any]? = { PhoneCommand.ask($0) }
    ) -> (known: Set<String>, reply: [String: Any])? {
        if isExtra {
            write(Self.pairingWarning + "\n")
            if !yes {
                write("Show pairing code (type yes) / Cancel (press Enter) ")
                guard read()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "yes" else {
                    write("Pairing cancelled.\n")
                    return nil
                }
            }
        }
        guard let before = request(["action": "status"]) else { return nil }
        let known = Set(Self.phones(before).map(\.id))
        guard let reply = request(["action": "pair"]) else { return nil }
        return (known, reply)
    }

    private func pair() async throws {
        guard let (known, reply) = beginPairing() else { throw ExitCode(1) }
        guard reply["ok"] as? Bool == true, let payload = reply["payload"] as? String else {
            print(reply["message"] as? String ?? "The pairing code could not be made.")
            throw ExitCode(1)
        }
        if let matrix = QRCode.encode(payload) {
            print("")
            for line in matrix.terminalLines() { print(line) }
            print("")
        }
        print("Open the Briglia app on the phone and scan this code. It works once, for 10 minutes.")
        print("No camera? Copy this text into the app instead:")
        print(payload)
        print("This phone starts a new chat. Earlier messages stay on the phone they were sent to.")
        guard !noWait else { return }
        let expires = (reply["expires_at"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970 + 600
        let serial = (reply["serial"] as? NSNumber)?.intValue ?? 0
        wait: while Date().timeIntervalSince1970 < expires {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let now = Self.ask(["action": "status"], timeout: 5) else { throw ExitCode(1) }
            if let joined = Self.phones(now).first(where: { !known.contains($0.id) }) {
                print("✔ Paired: \(joined.name) (id \(joined.id)).")
                return
            }
            let status = now["status"] as? [String: Any] ?? [:]
            switch Self.waitVerdict(
                open: status["pairing_open"] as? Bool == true, openSerial: (status["pairing_serial"] as? NSNumber)?.intValue ?? 0,
                mine: serial)
            {
            case .waiting:
                continue
            case .untracked:
                print(Self.untrackedCodeWords)
                throw ExitCode(1)
            case .ended:
                break wait
            }
        }
        print("The code is no longer valid. Run briglia phone pair again for a new one.")
        throw ExitCode(1)
    }
}

/// The running owner's phone switch, asked over the owner socket
/// (`phone_switch`, PHONE_MENU_DEFAULT_ON_PLAN §3.5). A caller's own
/// snapshot or environment never describes the owner; when it cannot be
/// asked, the answer says why and nothing is invented.
enum PhoneOwner {
    enum Answer {
        /// The owner's `phoneSwitchState()`.
        case state([String: Any])
        /// No Briglia holds this profile's instance lease.
        case notRunning
        /// The owner does not know `phone_switch` (a release before it).
        case older
        /// A Briglia holds the lease but did not answer.
        case noAnswer
        /// Whether a Briglia runs cannot be told: the instance lock cannot
        /// be examined (never taken as "not running").
        case unknown
    }

    /// Selftests only: the request (nil: the owner socket) and the lease probe.
    nonisolated(unsafe) static var requestForTesting: (([String: Any]) throws -> [String: Any])?
    nonisolated(unsafe) static var leaseProbeForTesting: (() -> UnleasedInstances.LockProbe)?

    /// Who holds this profile's instance lease, when the owner socket could
    /// not be reached: only a lock known to be free is "not running".
    static func liveness() -> Answer {
        switch leaseProbeForTesting?() ?? UnleasedInstances.probe(StoragePaths.dataRoot) {
        case .free: return .notRunning
        case .held: return .noAnswer
        case .unknown: return .unknown
        }
    }

    static func ask(timeout: Double = 5) -> Answer {
        do {
            let reply = try (requestForTesting ?? { try OwnerSocket.request($0, timeout: timeout) })(["type": "phone_switch"])
            guard reply["running"] is [String: Any] else { return .noAnswer }
            return .state(reply)
        } catch OwnerSocket.Failure.nack(let why) where why.contains("unknown request type") {
            return .older
        } catch OwnerSocket.Failure.unavailable {
            return liveness()
        } catch {
            return .noAnswer
        }
    }

    static func runningOn(_ state: [String: Any]) -> Bool {
        (state["running"] as? [String: Any])?["on"] as? Bool ?? false
    }

    private static func runningSource(_ state: [String: Any]) -> String {
        (state["running"] as? [String: Any])?["source"] as? String ?? ""
    }

    /// The words for an owner that could not be asked.
    static func words(_ answer: Answer) -> String {
        switch answer {
        case .state(let state): return runningWords(state)
        case .notRunning: return "Briglia is not running."
        case .older: return "The running Briglia is an older version: its phone app follows \(PhoneExperiment.key)=1. Update it (/upgrade) to use the switch."
        case .noAnswer: return "The running Briglia did not answer. Try again."
        case .unknown: return "Whether Briglia is running cannot be told right now (its instance lock cannot be examined). Try again."
        }
    }

    /// What the running owner runs with.
    static func runningWords(_ state: [String: Any]) -> String {
        let on = runningOn(state)
        switch runningSource(state) {
        case PhoneAppSwitch.Source.environmentOn.rawValue:
            return "Phone app: on in the running Briglia (set by \(PhoneExperiment.key)=1 in its environment)."
        case PhoneAppSwitch.Source.environmentOff.rawValue:
            return "Phone app: off in the running Briglia (set by \(PhoneExperiment.key)=0 in its environment)."
        default:
            return on ? "Phone app: on in the running Briglia."
                : "Phone app: off in the running Briglia. Switch it on (briglia menu, or briglia phone on), then restart Briglia (/restart)."
        }
    }

    /// `briglia phone status`'s first lines.
    static func statusWords(_ answer: Answer) -> String {
        let saved = PhoneAppSwitch.saved()
        let savedLine = "Saved choice: \(saved.on ? "on" : "off")\(saved.source == .default ? " (default)" : "")."
        guard case .state(let state) = answer else { return words(answer) + "\n" + savedLine }
        var lines = [runningWords(state), savedLine]
        if state["pending"] as? Bool == true { lines.append("The saved choice takes effect when Briglia restarts (/restart).") }
        return lines.joined(separator: "\n")
    }

    /// After a successful save of `saved` (round-2 note 1: a save the owner's
    /// environment overrides is said so, never "already in effect").
    static func afterSaveWords(saved: Bool, answer: Answer) -> String {
        let what = "Saved: phone app \(saved ? "on" : "off")."
        switch answer {
        case .notRunning:
            return what + " It takes effect when Briglia starts."
        case .older, .noAnswer, .unknown:
            return what + " " + words(answer)
        case .state(let state):
            switch runningSource(state) {
            case PhoneAppSwitch.Source.environmentOn.rawValue where !saved,
                 PhoneAppSwitch.Source.environmentOff.rawValue where saved:
                return what + " The running Briglia's environment sets \(PhoneExperiment.key)=\(saved ? "0" : "1"), so a restart with the same environment keeps it \(saved ? "off" : "on")."
            default:
                break
            }
            if state["pending"] as? Bool == true {
                return what + " It takes effect when Briglia restarts: send /restart to Briglia (Telegram or the app), or stop and start it."
            }
            return what + " The running Briglia already runs with it."
        }
    }
}
