import Foundation
#if os(macOS)
import Security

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
        /// From the SAME validated code object: the Info.plist bound to the
        /// signature and the main executable it seals (never a separate
        /// read of the files, which may have changed meanwhile).
        var bundleId: String? = nil
        var version: String? = nil
        var mainExecutable: String? = nil
        /// The signing identifier (a disk image's, e.g.
        /// `GoogleChrome-158.0.8127.108-GGRO`, is recorded at install).
        var identifier: String? = nil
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
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess, let dict = info as? [String: Any],
              let data = dict[kSecCodeInfoUnique as String] as? Data, !data.isEmpty else {
            return failure(errSecCSInternalError, "no signing information")
        }
        let plist = dict[kSecCodeInfoPList as String] as? [String: Any]
        return Outcome(ok: true, status: status, message: "valid", cdhash: data.map { String(format: "%02x", $0) }.joined(),
                       bundleId: plist?["CFBundleIdentifier"] as? String,
                       version: plist?["CFBundleShortVersionString"] as? String,
                       mainExecutable: (dict[kSecCodeInfoMainExecutable as String] as? URL)?.path,
                       identifier: dict[kSecCodeInfoIdentifier as String] as? String)
    }

    static func uniqueHash(_ code: SecStaticCode) -> String? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let dict = info as? [String: Any], let data = dict[kSecCodeInfoUnique as String] as? Data, !data.isEmpty else { return nil }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    static func failure(_ status: OSStatus, _ what: String) -> Outcome {
        let text = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
        return Outcome(ok: false, status: status == errSecSuccess ? errSecCSInternalError : status,
                       message: what == text ? text : "\(what) (\(text))")
    }
}
#endif
