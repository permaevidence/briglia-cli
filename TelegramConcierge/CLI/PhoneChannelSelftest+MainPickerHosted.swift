import BrigliaLink
import Foundation

extension PhoneChannelSelftest {
    static func mainPickerHostedArguments(_ args: [String], image: String, environment: [String: String]) -> Bool {
        let name = URL(fileURLWithPath: image).lastPathComponent
        return name.hasPrefix("briglia-mw-") && name.utf8.count > "briglia-mw-".utf8.count &&
            environment["BRIGLIA_BLOB_GUARD"] == "1" && environment[ComputerPeer.guardKey] == nil &&
            !environment.keys.contains(where: { $0.hasPrefix("BRIGLIA_SELFTEST_") }) &&
            args.elementsEqual([image, "__phone-channel-selftest", "--only", mainPickerHostedGroup], by: LinkText.same)
    }

    // Exercise the same policy as the callback and writer. Only the live
    // parent and feature sample are replaced with deterministic inputs.
    @MainActor static func mainPickerHosted(_ log: TransportLog) {
        typealias Launch = PhoneOperationActivation.Launch
        typealias State = HostContext.State
        let image = "/private/tmp/briglia-mw-picker"
        let publicImage = "/private/tmp/briglia"
        let args = [image, "__phone-channel-selftest", "--only", mainPickerHostedGroup]
        let env = ["BRIGLIA_BLOB_GUARD": "1"]
        log.check("MPHL01 private direct invocation only",
            mainPickerHostedArguments(args, image: image, environment: env) &&
            !mainPickerHostedArguments([publicImage] + args.dropFirst(), image: publicImage, environment: env) &&
            !mainPickerHostedArguments(args + ["--child"], image: image, environment: env) &&
            !mainPickerHostedArguments(args, image: image, environment: [:]) &&
            !groups.contains(mainPickerHostedGroup))

        let parent = HostPeer.Parent(pid: 31, seconds: 123, micros: 7)
        let reused = HostPeer.Parent(pid: 31, seconds: 123, micros: 8)
        let features = "unified_updates,host_api_max=1,runner_v1"
        var ordinary = State()
        ordinary.adopted = true
        ordinary.headless = true
        ordinary.hostValue = "mac-app/1"
        ordinary.nonce = "launch"
        ordinary.instanceID = String(repeating: "a", count: 32)
        ordinary.features = Set(features.components(separatedBy: ","))
        ordinary.parent = parent

        func picker(_ state: State, hosted: Bool = true, production: Bool = true, main: Bool = true) -> Launch {
            .picker(production: production, main: main, snapshot: (state, hosted))
        }
        func admits(_ purpose: Launch, _ state: State, _ current: HostPeer.Parent?,
                    _ raw: String?, hosted: Bool = true) -> Bool {
            purpose.admits(state, hosted: hosted) { original in
                HostPeer.runnerHost(original, features: raw, current: current)
            }
        }
        let pinned = picker(ordinary)
        log.check("MPHL02 ordinary daemon has the exact runner contract without computer discovery",
            !ordinary.features.contains(AssistantDiscovery.computer) &&
            HostPeer.runnerHost(ordinary, features: features, current: parent))
        #if os(macOS)
        log.check("MPHL03 ordinary Mac main picker accepts the matching live parent",
            admits(pinned, ordinary, parent, features))
        #else
        log.check("MPHL03 a synthetic Mac parent cannot enable hosted picking on this platform",
            !admits(pinned, ordinary, parent, features))
        #endif
        log.check("MPHL04 other operations still require the original hosted capability",
            !admits(.standard, ordinary, parent, features))
        log.check("MPHL05 neither a lab nor an extra owner can use the main exception",
            !admits(picker(ordinary, production: false), ordinary, parent, features) &&
            !admits(picker(ordinary, main: false), ordinary, parent, features))
        log.check("MPHL06 absent, reused and unrelated parents fail",
            !admits(pinned, ordinary, nil, features) && !admits(pinned, ordinary, reused, features) &&
            !admits(pinned, ordinary, .init(pid: 32, seconds: 123, micros: 7), features))
        var changed = ordinary
        changed.parent = reused
        log.check("MPHL07 a replacement host valid on its own cannot take over a waiting callback",
            HostPeer.runnerHost(changed, features: features, current: reused) &&
            !admits(pinned, changed, reused, features))
        log.check("MPHL08 missing or conflicting live features fail",
            !admits(pinned, ordinary, parent, nil) &&
            !admits(pinned, ordinary, parent, features + ",runner_v1") &&
            !admits(pinned, ordinary, parent, features + ",another"))
        changed = ordinary
        changed.features.insert(AssistantDiscovery.computer)
        log.check("MPHL09 a waiting picker cannot switch to a different launch policy",
            !admits(pinned, changed, parent, features) && !admits(pinned, ordinary, parent, features, hosted: false))
        log.check("MPHL10 no feature of the host replaces the runner proof",
            !admits(.standard, changed, nil, nil) && !admits(picker(changed), changed, nil, nil))
        log.check("MPHL11 a host variable without adoption as a host still fails",
            !admits(.standard, changed, nil, nil, hosted: false) &&
            !admits(picker(changed, hosted: false), changed, nil, nil, hosted: false))

        let partial = ["runner_v1", "host_api_max=1,runner_v1",
                       "unified_updates,runner_v1", features + ",runner_parent=31.123.7"]
        log.check("MPHL12 a runner token alone, partial contracts and setup-only features fail", partial.allSatisfy { raw in
            var state = ordinary
            state.features = Set(raw.components(separatedBy: ","))
            return !admits(picker(state), state, parent, raw)
        })
        let invalid: [(inout State) -> Void] = [
            { $0.adopted = false }, { $0.headless = false }, { $0.hostValue = "mac-app/2" },
            { $0.inherited = true }, { $0.supervised = true }, { $0.maximum = 2 },
            { $0.parent = nil }, { $0.nonce = nil }, { $0.instanceID = "" }, { $0.image = 0 }
        ]
        log.check("MPHL13 incomplete, inherited and supervised launches fail", invalid.allSatisfy { change in
            var state = ordinary
            change(&state)
            return !admits(picker(state), state, parent, features)
        })
        log.check("MPHL14 an unavailable launch snapshot cannot authorize an ordinary host",
            !admits(.picker(production: true, main: true, snapshot: nil), ordinary, parent, features))
        var terminal = State()
        terminal.adopted = true
        log.check("MPHL15 terminal chat retains its previous launch decision",
            admits(.standard, terminal, nil, nil, hosted: false) &&
            admits(picker(terminal, hosted: false), terminal, nil, nil, hosted: false))
        terminal.headless = true
        log.check("MPHL16 an unhosted daemon still needs no parent",
            admits(.standard, terminal, nil, nil, hosted: false) &&
            admits(picker(terminal, hosted: false), terminal, nil, nil, hosted: false))
    }
}
