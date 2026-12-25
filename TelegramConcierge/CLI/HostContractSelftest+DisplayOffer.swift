import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Direct group only. All discovery facts and responder hashes are synthetic.
enum HostContractDisplayOffer {
    private typealias Object = [String: Any]
    private static let cdhash = "0123456789abcdef0123456789abcdef01234567"
    private static let generation = "abcdef01-2345-4678-9abc-def012345678"

    @MainActor
    static func run(_ log: HostCheckLog) async {
        let process = ProcessInfo.processInfo
        let home = process.environment["HOME"] ?? ""
        let isolated = adaCLIVersion.hasSuffix("-dev") && process.processName != "briglia"
            && HostContractRoutePicker.checkRoots(log) && AssistantProfile.isDefault && MemberEntry.current == nil
            && home.count > "/tmp/bhc-".count && !home.dropFirst("/tmp/bhc-".count).contains("/")
            && StoragePaths.configRoot.path == home + "/c/briglia" && StoragePaths.dataRoot.path == home + "/d/briglia"
            && (0...2).allSatisfy { fcntl(Int32($0), F_GETFD) >= 0 }
        log.check("DO01 private dev roots, unleased default and intact descriptors", isolated)
        guard isolated else { return }
        log.check("DO02 direct group only", !HostContractSelftest.groups.contains("display-offer"))

        let facts: Object = ["runner_api": 1, "registry": true, "supervisor": false,
                             "main_generation": generation, "has_extras": true]
        func changing(_ key: String, _ value: Any?) -> Object {
            var copy = facts
            copy[key] = value
            return copy
        }

        log.check("DO03 registered with extras adds only integer API 1", matches(facts, offered: true))
        log.check("DO04 registered without extras still offers the verb",
                  matches(changing("has_extras", false), offered: true))
        var extended = changing("supervisor", "not_known")
        extended["future"] = ["values": [true, 1, "Cafe\u{301}", NSNull()] as [Any]]
        log.check("DO05 unrelated and unknown fields survive unchanged", matches(extended, offered: true))
        let solo: Object = ["runner_api": 1, "registry": false, "supervisor": false, "has_extras": false]
        log.check("DO06 fresh solo keeps the original facts", matches(solo))
        log.check("DO07 extra profile even with complete facts", matches(facts, isDefault: false))
        log.check("DO08 no responder hash", matches(facts, hash: nil))
        log.check("DO09 short hash", matches(facts, hash: String(cdhash.dropLast())))
        log.check("DO10 long hash", matches(facts, hash: cdhash + "0"))
        log.check("DO11 uppercase hash", matches(facts, hash: cdhash.uppercased()))
        log.check("DO12 non-hex hash", matches(facts, hash: String(cdhash.dropLast()) + "g"))

        log.check("DO13 missing runner API", matches(changing("runner_api", nil)))
        log.check("DO14 different runner API", matches(changing("runner_api", 2)))
        log.check("DO15 boolean runner API", matches(changing("runner_api", true)))
        log.check("DO16 boxed boolean runner API", matches(changing("runner_api", NSNumber(value: true))))
        log.check("DO17 floating point runner API", matches(changing("runner_api", 1.0)))
        log.check("DO18 string runner API", matches(changing("runner_api", "1")))
        log.check("DO19 absent registry despite generation", matches(changing("registry", false)))
        log.check("DO20 missing registry fact", matches(changing("registry", nil)))
        log.check("DO21 unknown registry", matches(changing("registry", "not_known")))
        log.check("DO22 integer registry", matches(changing("registry", 1)))
        log.check("DO23 boxed integer registry", matches(changing("registry", NSNumber(value: 1))))
        log.check("DO24 missing extras fact", matches(changing("has_extras", nil)))
        log.check("DO25 unknown extras", matches(changing("has_extras", "not_known")))
        log.check("DO26 zero extras number", matches(changing("has_extras", 0)))
        log.check("DO27 nonzero extras number", matches(changing("has_extras", 1)))
        log.check("DO28 boxed extras number", matches(changing("has_extras", NSNumber(value: 0))))
        log.check("DO29 null extras", matches(changing("has_extras", NSNull())))
        log.check("DO30 missing main generation", matches(changing("main_generation", nil)))
        log.check("DO31 unknown main generation", matches(changing("main_generation", "not_known")))
        log.check("DO32 uppercase UUID", matches(changing("main_generation", generation.uppercased())))
        log.check("DO33 invalid UUID digit", matches(changing("main_generation", String(generation.dropLast()) + "g")))
        let compact = generation.replacingOccurrences(of: "-", with: "")
        log.check("DO34 compact UUID", matches(changing("main_generation", compact)))
        log.check("DO35 trailing newline", matches(changing("main_generation", generation + "\n")))
        log.check("DO36 non-string generation", matches(changing("main_generation", 1)))
    }

    // Compare native types as well as exact JSON. Numeric equality alone
    // can hide a change from true to 1 or from an integer to a double.
    private static func matches(_ facts: Object, isDefault: Bool = true, hash: String? = cdhash,
                                offered: Bool = false) -> Bool {
        let actual = HostDiscover.withDisplayOffer(facts, isDefault: isDefault, responderCDHash: hash)
        var expected = facts
        if offered { expected["display_roster_api"] = 1 }
        for (key, value) in expected {
            guard let found = actual[key], type(of: found) == type(of: value) else { return false }
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys]),
              let result = try? JSONSerialization.data(withJSONObject: actual, options: [.sortedKeys]) else { return false }
        return result == bytes
    }
}
