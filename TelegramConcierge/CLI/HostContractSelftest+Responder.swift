import Foundation
#if os(macOS)
import Darwin
import Security
#endif

/// 0.2.80 (`responder`): `responder_cdhash`, the answering process's own
/// code directory hash, on every object setup-api writes to stdout. The
/// property tested is that two observations of the same running signed
/// image agree: the child's own value and this process's reading of that
/// child by its audit token, done with the Mac app's own calls. Linux: the
/// field is absent and not among the capabilities.
enum HostContractResponder {
    static func isHash(_ value: Any?) -> Bool {
        guard let text = value as? String else { return false }
        return text.count == 40 && text.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    static func run(_ log: HostCheckLog) async {
        #if os(macOS)
        presence(log)
        sameImage(log)
        #else
        let status = HostContractProviderOps.setupAPI("status")
        log.check("CH5 Linux: no responder_cdhash in the answers, and not among the capabilities",
                  ResponderIdentity.cdhash == nil && status?["responder_cdhash"] == nil
                    && (status?["capabilities"] as? [String])?.contains("responder_cdhash") == false, "\(status ?? [:])")
        #endif
    }

    #if os(macOS)
    // CH4: on every answer, one value for the one binary.
    private static func presence(_ log: HostCheckLog) {
        let status = HostContractProviderOps.setupAPI("status")
        let discover = HostContractProviderOps.setupAPI("discover")
        let probe = HostContractProviderOps.setupAPI("probe", ["nonesuch": true])
        let refused = HostContractProviderOps.setupAPI("apply", ["telegram": ["remove": true, "keep_a_way": true]])
        let unknown = HostContractLab.run([HostContractLab.selfPath, "setup-api", "nonesuch-verb"], environment: HostContractLab.childEnvironment([:]),
                                          input: nil, timeout: 60)
        let transport = HostContractLab.lastJSONLine(unknown.output)
        // A line of the Telegram pairing session (development stand-in for
        // Telegram; an operation it does not know).
        let pairing = HostContractLab.Child([HostContractLab.selfPath, "setup-api", "telegram-pair"],
                                            environment: HostContractLab.childEnvironment([TelegramPairSession.fakeKey: "1"]))
        var pairingLine: [String: Any]?
        if pairing.start() {
            pairing.send("{\"op\":\"nonesuch\"}")
            _ = HostContractLab.waitUntil(20) { pairing.text.contains("unknown_op") }
            pairing.closeInput()
            _ = pairing.wait(15)
            pairingLine = HostContractLab.lastJSONLine(pairing.text)
        }
        let answers = [status, discover, probe, refused, transport, pairingLine]
        let values = Set(answers.compactMap { $0?["responder_cdhash"] as? String })
        log.check("CH4 status, discover, probe, an apply refusal, a transport error and a telegram-pair line each carry responder_cdhash (40 lowercase hex), one value",
                  answers.allSatisfy { isHash($0?["responder_cdhash"]) } && values.count == 1
                    && (status?["capabilities"] as? [String])?.contains("responder_cdhash") == true,
                  "\(answers.map { ($0?["responder_cdhash"] as? String) ?? "-" })")
        let fallback = (try? JSONSerialization.jsonObject(with: SetupAPICore.encodeFailedLine())) as? [String: Any]
        log.check("CH4b the literal encode_failed answer carries this process's own value",
                  ResponderIdentity.cdhash != nil && fallback?["responder_cdhash"] as? String == ResponderIdentity.cdhash
                    && (fallback?["error"] as? [String: Any])?["code"] as? String == "encode_failed", "\(fallback ?? [:])")
    }

    /// A child of `path` in the `cdhash` role: it answers `cached` (its
    /// one value) and `fresh` (a new reading) on its stdin, one line each.
    final class HashChild {
        let process = Process()
        let input = Pipe(), output = Pipe()
        private var buffer = Data()
        init?(_ path: String) {
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["__host-contract-selftest", "--role", "cdhash"]
            process.environment = HostContractLab.childEnvironment([:])
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil, line() == "ready" else { return nil }
        }
        var pid: pid_t { process.processIdentifier }
        func line() -> String? {
            while true {
                if let range = buffer.firstRange(of: Data([10])) {
                    let text = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                    buffer.removeSubrange(..<range.upperBound)
                    return text
                }
                let chunk = output.fileHandleForReading.availableData
                if chunk.isEmpty { return nil }
                buffer.append(chunk)
            }
        }
        func ask(_ word: String) -> String? {
            try? input.fileHandleForWriting.write(contentsOf: Data((word + "\n").utf8))
            return line()
        }
        func end() { try? input.fileHandleForWriting.close(); process.waitUntilExit() }
    }

    /// The Mac app's reading of a running process's code (`Spawn.swift`
    /// `guestCode` + `unique`): its audit token, a valid dynamic code, the
    /// signing information's unique hash.
    static func auditReading(_ pid: pid_t) -> String? {
        var task: mach_port_name_t = 0
        guard task_name_for_pid(mach_task_self_, pid, &task) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, task) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(task, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count) }
        }
        guard status == KERN_SUCCESS else { return nil }
        let data = withUnsafeBytes(of: &token) { Data($0) }
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: data] as CFDictionary, [], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess else { return nil }
        return unique(unsafeBitCast(code, to: SecStaticCode.self), dynamic: true)
    }

    /// A file's own code directory hash (not running).
    static func fileReading(_ path: String) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        return unique(code, dynamic: false)
    }

    private static func unique(_ code: SecStaticCode, dynamic: Bool) -> String? {
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation) | (dynamic ? UInt32(kSecCSDynamicInformation) : 0))
        guard SecCodeCopySigningInformation(code, flags, &info) == errSecSuccess,
              let dict = info as? [String: Any], let unique = dict[kSecCodeInfoUnique as String] as? Data else { return nil }
        return unique.map { String(format: "%02x", $0) }.joined()
    }

    /// A copy of this binary at `name` in the group's temporary folder,
    /// re-signed ad hoc with `options` (nil: as built), its bundle beside.
    static func copy(_ name: String, sign options: [String]?) -> String? {
        let source = URL(fileURLWithPath: HostContractLab.selfPath).resolvingSymlinksInPath()
        let dest = URL(fileURLWithPath: HostContractRoles.labTemporary).appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dest)
        guard (try? FileManager.default.copyItem(at: source, to: dest)) != nil else { return nil }
        SelftestBundle.linkBeside(dest, source: source)
        if let options {
            let sign = Process()
            sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            sign.arguments = ["-s", "-", "-f"] + options + [dest.path]
            sign.standardOutput = FileHandle.nullDevice
            sign.standardError = FileHandle.nullDevice
            guard (try? sign.run()) != nil else { return nil }
            sign.waitUntilExit()
            guard sign.terminationStatus == 0 else { return nil }
        }
        return dest.path
    }

    // CH1–CH3.
    private static func sameImage(_ log: HostCheckLog) {
        guard let built = copy("ch-built", sign: nil), let adhoc = copy("ch-adhoc", sign: []), let runtime = copy("ch-runtime", sign: ["-o", "runtime"]) else {
            return log.check("CH setup: three signed copies of the binary", false)
        }
        for (label, path) in [("CH1 the linker-signed build", built), ("CH2 a copy re-signed ad hoc", adhoc), ("CH2b a copy with the hardened runtime", runtime)] {
            guard let child = HashChild(path) else { log.check("\(label): its child started", false); continue }
            let observed = auditReading(child.pid)
            let reported = child.ask("cached")
            child.end()
            log.check("\(label): the child's own value equals the audit-token reading of that same running child (40 lowercase hex)",
                      isHash(observed) && reported == observed, "\(String(describing: reported)) vs \(String(describing: observed))")
        }
        // CH3: the executable replaced while the child runs.
        let replacement = fileReading(runtime)
        guard let child = HashChild(adhoc) else { return log.check("CH3: its child started", false) }
        let before = auditReading(child.pid)
        let cached = child.ask("cached")
        let swapped = rename(runtime, adhoc) == 0
        let fresh = child.ask("fresh")
        let cachedAfter = child.ask("cached")
        child.end()
        log.check("CH3 the file replaced by a differently signed copy while the child runs: a fresh reading is absent; the value read before stays the original audit-token reading",
                  swapped && replacement != nil && replacement != before && isHash(before) && cached == before
                    && fresh == "none" && cachedAfter == before,
                  "before \(String(describing: before)) fresh \(String(describing: fresh)) replacement \(String(describing: replacement))")
        for path in [built, adhoc] { try? FileManager.default.removeItem(atPath: path) }
    }
    #endif

    /// The child's side (`--role cdhash`).
    static func childRole() -> Never {
        print("ready"); fflush(stdout)
        while let word = readLine() {
            switch word {
            case "cached": print(ResponderIdentity.cdhash ?? "none")
            case "fresh": print(ResponderIdentity.compute() ?? "none")
            default: print("?")
            }
            fflush(stdout)
        }
        exit(0)
    }
}
