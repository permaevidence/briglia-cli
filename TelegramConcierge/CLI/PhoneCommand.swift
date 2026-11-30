import ArgumentParser
import Foundation

/// `briglia phone …` (experimental phone channel, stage S6; hidden, and
/// refused without the experimental switch): pair a phone, list the phones,
/// remove one, reset the phone link. Every action is done by the running
/// Briglia, which owns the phone link and its relay connections; this
/// command asks it over the owner socket (peer-UID verified) and prints
/// the answer. With no Briglia running there is nothing to ask: the
/// command says so.
struct PhoneCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "phone",
        abstract: "Pair and manage phones of the Briglia app (experimental)",
        shouldDisplay: false
    )

    @Argument(help: "pair | list | status | unpair <name or id> | reset | relays [list | add <wss URL> | remove <wss URL> | reset] | blobs [list | add <https URL> | remove <https URL> | reset] | push [show | set <https URL> | reset]")
    var action: String = "list"

    @Argument(help: "For unpair: the phone's name or id. For blobs: list, add, remove or reset, and the host's address")
    var phone: [String] = []

    @Flag(name: .long, help: "With unpair: also tell the phone to erase its chat when it is next online (for a lost phone; Briglia keeps trying for 30 days)")
    var erase = false

    @Flag(name: .long, help: "With reset: do not ask for confirmation")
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
            print(notRunning)
        } catch OwnerSocket.Failure.nack(let why) {
            print(why.contains("unknown request type")
                ? "The running Briglia was started without the phone app (\(PhoneExperiment.key)=1). Restart it with the switch on."
                : why)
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
        guard PhoneExperiment.isEnabled() else {
            print("✖ The phone app is not available in this version yet.")
            throw ExitCode(2)
        }
        switch action {
        case "list", "status":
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
                print("Reset the phone link? Every phone is removed and has to be paired again, and each starts an empty chat.")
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
        let health = relays["health"] as? [[String: Any]] ?? []
        for address in list {
            let entry = health.first { ($0["address"] as? String) == address }
            let up = entry.map { $0["up"] as? Bool == true ? "connected" : "not connected" } ?? "not dialled now"
            print("  \(address)  (\(up))")
        }
        for kept in relays["kept"] as? [String] ?? [] { print("  \(kept): kept for phones that were told it") }
        if relays["pending"] as? Bool == true { print("The paired phones are being told the new list; the old relays stay until each phone has it.") }
        if reply["ok"] as? Bool != true { throw ExitCode(1) }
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

    private func pair() async throws {
        guard let before = Self.ask(["action": "status"]) else { throw ExitCode(1) }
        let known = Set(Self.phones(before).map(\.id))
        guard let reply = Self.ask(["action": "pair"]) else { throw ExitCode(1) }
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
