import Foundation
#if os(macOS)
import Security

/// `int csops(pid_t, unsigned int ops, void *useraddr, size_t usersize)`
/// (libsystem_kernel; `CS_OPS_CDHASH` = 5).
@_silgen_name("csops")
private func briglia_csops(_ pid: pid_t, _ ops: UInt32, _ useraddr: UnsafeMutableRawPointer?, _ usersize: Int) -> Int32

/// In-process code-signature checks with the Security framework (plan §26.2,
/// §26.3). Never a `/usr/bin` shim, never `stapler`; `/usr/bin/codesign` and
/// `/usr/sbin/spctl` are for diagnostics only.
enum MacCodeCheck {
    struct Outcome: Equatable {
        var ok: Bool
        var status: OSStatus
        var message: String
        /// The code directory hash (hex) of the validated code: for an app,
        /// the main executable of this Mac's architecture. Its Info.plist
        /// hash is inside the code directory, so the cdhash also fixes the
        /// version.
        var cdhash: String? = nil
    }

    enum Depth {
        /// Detection: nested code and every architecture, NOT strict.
        case deep
        /// Install verification (§26.3): deep plus strict validation.
        case strict
    }

    static func flags(_ depth: Depth) -> SecCSFlags {
        var f: UInt32 = kSecCSCheckNestedCode | kSecCSCheckAllArchitectures
        if depth == .strict { f |= kSecCSStrictValidate }
        return SecCSFlags(rawValue: f)
    }

    /// Validates the code at `path` (an app bundle or a disk image) against
    /// `requirement`. Every failure, including one the Security framework
    /// cannot explain, is a failure.
    static func validate(_ path: String, requirement: String, depth: Depth) -> Outcome {
        var code: SecStaticCode?
        let url = URL(fileURLWithPath: path) as CFURL
        var status = SecStaticCodeCreateWithPath(url, [], &code)
        guard status == errSecSuccess, let code else { return failure(status, "cannot read the signature") }
        var req: SecRequirement?
        status = SecRequirementCreateWithString(requirement as CFString, [], &req)
        guard status == errSecSuccess, let req else { return failure(status, "the compiled requirement does not parse") }
        var errors: Unmanaged<CFError>?
        status = SecStaticCodeCheckValidityWithErrors(code, flags(depth), req, &errors)
        guard status == errSecSuccess else {
            let detail = errors?.takeRetainedValue().localizedDescription
            return failure(status, detail ?? "signature check failed")
        }
        guard let hash = uniqueHash(code) else { return failure(errSecCSInternalError, "no code directory hash") }
        return Outcome(ok: true, status: status, message: "valid", cdhash: hash)
    }

    static func uniqueHash(_ code: SecStaticCode) -> String? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let dict = info as? [String: Any], let data = dict[kSecCodeInfoUnique as String] as? Data, !data.isEmpty else { return nil }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    /// The RUNNING process `pid` (normally held suspended right after exec):
    /// its kernel-recorded code must satisfy `requirement` and have exactly
    /// `cdhash`. This binds an admission to the code actually executed: an
    /// app replaced or updated after detection fails here (§26.4).
    static func validateRunning(pid: pid_t, requirement: String, cdhash: String) -> Outcome {
        var code: SecCode?
        let attrs = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        var status = SecCodeCopyGuestWithAttributes(nil, attrs, [], &code)
        guard status == errSecSuccess, let code else { return failure(status, "cannot read the running code") }
        var req: SecRequirement?
        status = SecRequirementCreateWithString(requirement as CFString, [], &req)
        guard status == errSecSuccess, let req else { return failure(status, "the compiled requirement does not parse") }
        var errors: Unmanaged<CFError>?
        status = SecCodeCheckValidityWithErrors(code, [], req, &errors)
        guard status == errSecSuccess else {
            return failure(status, errors?.takeRetainedValue().localizedDescription ?? "the running code fails the requirement")
        }
        // The kernel's own record of the executed main binary, never the
        // file on disk (which may already have been replaced).
        guard let running = kernelCDHash(pid) else {
            return failure(errSecCSInternalError, "no code directory hash for the running code")
        }
        guard running == cdhash else {
            return Outcome(ok: false, status: errSecCSReqFailed, message: "the running code (\(running.prefix(12))…) is not the admitted one (\(cdhash.prefix(12))…)", cdhash: running)
        }
        return Outcome(ok: true, status: errSecSuccess, message: "valid", cdhash: running)
    }

    /// `csops(CS_OPS_CDHASH)`: the 20-byte code directory hash the kernel
    /// recorded at exec (the same truncated form as `kSecCodeInfoUnique`).
    static func kernelCDHash(_ pid: pid_t) -> String? {
        var buf = [UInt8](repeating: 0, count: 20)
        let rc = buf.withUnsafeMutableBytes { briglia_csops(pid, 5, $0.baseAddress, 20) }
        guard rc == 0, buf.contains(where: { $0 != 0 }) else { return nil }
        return buf.map { String(format: "%02x", $0) }.joined()
    }

    static func failure(_ status: OSStatus, _ what: String) -> Outcome {
        let text = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
        return Outcome(ok: false, status: status == errSecSuccess ? errSecCSInternalError : status,
                       message: what == text ? text : "\(what) (\(text))")
    }
}
#endif
