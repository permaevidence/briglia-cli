import BrigliaLink
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

extension PhoneChannelSelftest.ComputerPeer {
    static let controlCount = 22

    // No listener, relay group, service, offer file or subprocess. Exercise
    // the same admission predicates and responder with fixed synthetic inputs.
    @MainActor static func controls(_ log: TransportLog, _ home: Home) async throws {
        let mode = Self.loopback
        let image = "/image/briglia-mw-p0123456789abcd"
        let args = [image, "__phone-channel-selftest", "--only", mode.rawValue]
        let bad: [[String]] = [
            [image, "__phone-channel-selftest", "--child", "--only", mode.rawValue],
            args + ["--stop-after", "LX01"], args + ["--smoke-batch", "main"],
            Array(args.dropLast()) + [mode.rawValue + ",host-lazy"],
            Array(args.dropLast()) + [mode.rawValue + "," + mode.rawValue],
            Array(args.dropLast()) + [mode.rawValue + ","],
            [image, "__phone-channel-selftest", "--only=" + mode.rawValue],
            ["other"] + Array(args.dropFirst())
        ]
        log.check("LP01 exact singleton only", mode.exact(args, image: image) &&
                  bad.allSatisfy { !mode.exact($0, image: image) })
        log.check("LP02 ordinary selection and defaults remain independent",
                  !selected(nil) && !selected("host-lazy,host-exchange") &&
                  allCases.allSatisfy { selected($0.rawValue) && !PhoneChannelSelftest.groups.contains($0.rawValue) })
        let name = "briglia-mw-p0123456789abcd"
        log.check("LP03 private image name", imageName(name) &&
                  ["briglia", "briglia-mw-p", name.uppercased(), name + "0", String(name.dropLast()),
                   "briglia-mw-p0123456789abcG"].allSatisfy { !imageName($0) })
        let env = ProcessInfo.processInfo.environment
        let actual = ProcessInfo.processInfo.processName
        log.check("LP04 missing guard and ambient overrides refused",
                  matches(env, root: home.root, name: actual) && env.keys.filter { $0 != "__CF_USER_TEXT_ENCODING" }.allSatisfy {
                      var changed = env
                      changed[$0] = nil
                      guard !matches(changed, root: home.root, name: actual) else { return false }
                      changed[$0] = "other"
                      return !matches(changed, root: home.root, name: actual)
                  } && !matches(env.merging(["PATH": "/bin"]) { _, new in new }, root: home.root, name: actual))
        let temporary = home.root + "/"
        log.check("LP05 no alternate scratch spellings", scratch(temporary) == home.root &&
                  [home.root, temporary + "/", temporary + "../", temporary + "child/", "/tmp/", "/",
                   temporary.replacingOccurrences(of: "briglia-iso4.", with: "other.")].allSatisfy { scratch($0) == nil })
        var file = stat()
        file.st_uid = geteuid()
        file.st_nlink = 1
        file.st_mode = mode_t(S_IFREG) | 0o600
        var link = file, shared = file, exposed = file, foreign = file
        link.st_mode = mode_t(S_IFLNK) | 0o600
        shared.st_nlink = 2
        exposed.st_mode |= 0o040
        foreign.st_uid = 0
        log.check("LP06 exclusive private regular file only", regular(file, mode: 0o600) &&
                  [link, shared, exposed, foreign].allSatisfy { !regular($0, mode: 0o600) })

        let pin = try Pin(23456)
        let local = "ws://127.0.0.1:23456/"
        let alternate = "ws://127.0.0.1:23457/"
        log.check("LP07 one exact numeric loopback endpoint", pin.resolve(local) == pin.endpoint &&
                  [alternate, "ws://localhost:23456/", "ws://127.0.0.2:23456/", "ws://127.0.0.1:23456",
                   "wss://127.0.0.1:23456/", local + "path"].allSatisfy { pin.resolve($0) == nil } &&
                  [0, 1023, 65536].allSatisfy { (try? Pin($0)) == nil })
        let main = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let phone = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        let now: Int64 = 1_800_000_000
        func sample(_ relays: [String], name: String = "First", lifetime: Int64 = 60) throws -> String {
            try PairingOffer(assistant: main, relays: relays, secret: Array(repeating: 7, count: PairingOffer.secretBytes),
                             name: name, expiresAt: now + lifetime).payload()
        }
        let text = try sample([local])
        func refused(_ value: String) -> Bool { (try? pin.payload(value, main: main, now: now)) == nil }
        log.check("LP08 canonical bytes only", try pin.payload(text, main: main, now: now) == Data(text.utf8) &&
                  ["", " " + text, text + "\n", text + text, text.replacingOccurrences(of: "%2F", with: "%2f")].allSatisfy(refused))
        let invalid = try [sample([alternate]), sample([local, alternate]), sample([local], name: "Other"),
                           sample([local], lifetime: 0), sample([local], lifetime: PairingOffer.lifetimeSeconds + 1)]
        log.check("LP09 alternate relay, main, name and lifetime refused",
                  invalid.allSatisfy(refused) && (try? pin.payload(text, main: phone, now: now)) == nil)

        var reads = Reads(main: main, phone: phone, pairing: 1, wipe: 0)
        let first = try Reads.document("0123456789abcdef")
        let refresh = try Reads.document("fedcba9876543210")
        let directory = try AssistantDiscovery.directoryRequest(id: "ad.12345678-ABCD-4012-8555-123456789012")
        let picker = try AssistantDiscovery.pickerRequest(id: "ad.12345678-ABCD-4012-8555-123456789013")
        func context(_ request: ControlMessage, device: LinkPublicKey? = nil, pairing: Int64 = 1,
                     wipe: Int64 = 0, revoked: Bool = false) -> PhoneRequestContext {
            let validity = PhoneRequestValidity()
            if revoked { validity.revoke() }
            return PhoneRequestContext(device: device ?? phone, requestID: request.requestID ?? "",
                                       pairingGeneration: pairing, wipeGeneration: wipe, validity: validity)
        }
        func rejects(_ message: ControlMessage, _ provided: PhoneRequestContext? = nil) -> Bool {
            var copy = reads
            return (try? copy.answer(message, context: provided ?? context(message))) == nil
        }
        log.check("LP10 foreign or mismatched callback", rejects(first, context(first, device: main)) &&
                  rejects(first, context(refresh)))
        log.check("LP11 stale pairing, wipe or revoked callback", rejects(first, context(first, pairing: 2)) &&
                  rejects(first, context(first, wipe: 1)) && rejects(first, context(first, revoked: true)))
        let wrong = try [
            ControlMessage(content: #"{"t":"state_get","id":"0123456789abcdef","sections":["status"]}"#),
            ControlMessage(content: #"{"t":"state_get","id":"0123456789abcdef","sections":["assistants"],"caps":["computer_v1"]}"#),
            ControlMessage(content: #"{"t":"stop","id":"0123456789abcdef"}"#),
            AssistantDiscovery.pushRouteRequest(id: "ad.12345678-ABCD-4012-8555-123456789014"),
            Reads.document("bad")
        ]
        log.check("LP12 malformed reads, other capabilities and actions refused", wrong.allSatisfy { rejects($0) })
        func working(_ reply: ControlMessage, _ request: ControlMessage) -> Bool {
            reply.type == .state && reply.requestID == request.requestID && reply.number("v") == 1 &&
                reply.value("sections")?.member("status")?.member("activity")?.stringValue == "working" &&
                reply.value("sections")?.member("assistants")?.member("computer") == nil && !reply.carriesSecret
        }
        let initial = try reads.answer(first, context: context(first))
        log.check("LP13 ordinary initial state retains legacy lines", working(initial, first) &&
                  initial.value("sections")?.member("assistants")?.member("lines")?.arrayValue == [.string("First")])
        log.check("LP14 replay and premature refresh refused", rejects(first) && rejects(refresh) && !reads.complete)
        let result = try reads.answer(directory, context: context(directory))
        let listing = try AssistantDiscovery.directory(in: result, for: directory, main: main)
        let entry = listing?.entries.first
        log.check("LP15 authenticated directory shape", listing?.entries.count == 1 && listing?.canCreate == false &&
                  entry?.name == "First" && entry?.identity.isMain == true && entry?.identity.key == main &&
                  entry?.state == .working && !result.carriesSecret)
        log.check("LP16 directory bound to computer and request",
                  (try? AssistantDiscovery.directory(in: result, for: directory, main: phone)) == nil &&
                  (try? AssistantDiscovery.directory(in: initial, for: directory, main: main)) == nil)
        let vacant = try reads.answer(picker, context: context(picker))
        log.check("LP17 no picker data or push capability", vacant.requestID == picker.requestID &&
                  vacant.value("sections")?.member("providers")?.member("list")?.arrayValue == [] &&
                  vacant.value("sections")?.member("providers")?.member("picker") == nil &&
                  result.value("sections")?.member("assistants")?.member(AssistantDiscovery.pushRoute) == nil)
        log.check("LP18 probes cannot count as refresh", !reads.complete && reads.documents.count == 1 &&
                  rejects(directory) && rejects(picker))
        let next = try reads.answer(refresh, context: context(refresh))
        log.check("LP19 fresh second answer", reads.complete && working(next, refresh) && initial.requestID != next.requestID)
        let third = try Reads.document("abababababababab")
        log.check("LP20 no third read or reused id", rejects(first) && rejects(refresh) && rejects(third))
        let carrier = Carriers()
        let unbound = await carrier.phoneState(first, context: context(first))
        log.check("LP21 detached carrier refuses state", unbound == nil && carrier.failed)
        file.st_size = 100
        let stamp = PhonePublicIdentity.fileStamp(file)
        var replaced = file, changed = file, linked = file
        replaced.st_ino = 1
        linked.st_nlink = 2
        #if canImport(Darwin)
        changed.st_ctimespec.tv_nsec = 1
        #else
        changed.st_ctim.tv_nsec = 1
        #endif
        log.check("LP22 cleanup refuses a replaced, changed or linked fixture",
                  unchanged(file, stamp: stamp, size: 100) && !unchanged(file, stamp: stamp, size: 99) &&
                  [replaced, changed, linked].allSatisfy { !unchanged($0, stamp: stamp, size: 100) })
    }
}
