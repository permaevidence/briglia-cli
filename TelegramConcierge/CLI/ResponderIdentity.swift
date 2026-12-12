import Foundation
#if os(macOS)
import Security
#endif

/// The answering process's own code, for a managing program that checks the
/// process it started before a call that carries a key (Mac app plan §5.3).
/// `setup-api` puts it in every object it writes to stdout as
/// `responder_cdhash`. A launcher at the install path that forwards to
/// another CLI process therefore answers with that other process's code,
/// which differs from the launcher's own.
enum ResponderIdentity {
    /// Lowercase hex of the running code's CDHash, read the way a managing
    /// program reads it for a process by its audit token (the Mac app's
    /// `guestCode` + `unique`), on this process itself:
    /// - `SecCodeCopySelf`, then `SecCodeCheckValidity` must succeed: the
    ///   kernel's view of the running code is valid AND the file on disk is
    ///   still the code that runs (a replaced executable fails here);
    /// - only then is `kSecCodeInfoUnique` (Security takes it from the
    ///   static code's selected code directory) the running image's;
    /// - exactly 20 bytes.
    /// nil on any failure; always nil on Linux. Computed once, at the
    /// process's first reply.
    static let cdhash: String? = compute()

    static func compute() -> String? {
        #if os(macOS)
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, SecCSFlags(), nil) == errSecSuccess else { return nil }
        var information: CFDictionary?
        // A SecCode is accepted wherever a SecStaticCode is (the same CF
        // type family); the flags are the managing program's own.
        let flags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation) | UInt32(kSecCSDynamicInformation))
        guard SecCodeCopySigningInformation(unsafeBitCast(code, to: SecStaticCode.self), flags, &information) == errSecSuccess,
              let dictionary = information as? [String: Any],
              let unique = dictionary[kSecCodeInfoUnique as String] as? Data, unique.count == 20 else { return nil }
        return unique.map { String(format: "%02x", $0) }.joined()
        #else
        return nil
        #endif
    }
}
