import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - The conversion profile: no network, no macros (plan v7.11 §34.7 item 1)
//
// Every conversion's fresh profile (`-env:UserInstallation`) gets
// `user/registrymodifications.xcu` before LibreOffice starts:
// - HTTP and HTTPS through a dead proxy (127.0.0.1:9, manual proxy type, no
//   bypass list), so a linked image, an external graphic or a WEBSERVICE()
//   formula in an untrusted document fetches nothing;
// - untrusted referer links blocked, macros and active content off;
// - Writer and Calc link updates "never".
// Recalculation on load stays at LibreOffice's default (a "never" setting
// would break exporting uncached formulas, known-truth `=A2+A3` → 42).
// A profile that cannot be written refuses the conversion; LibreOffice never
// starts without it.

enum OfficeProfile {
    static let deadProxyHost = "127.0.0.1"
    static let deadProxyPort = 9

    /// (component path, property, XML value) in file order.
    static var settings: [(String, String, String)] {
        // ooInetProxyType: 0 none, 1 automatic (asks the system first), 2 manual
        // (LibreOffice 26.8.3.1 Inet.xcs): manual, so only the dead proxy is used.
        [("/org.openoffice.Inet/Settings", "ooInetProxyType", "2"),
         ("/org.openoffice.Inet/Settings", "ooInetHTTPProxyName", deadProxyHost),
         ("/org.openoffice.Inet/Settings", "ooInetHTTPProxyPort", "\(deadProxyPort)"),
         ("/org.openoffice.Inet/Settings", "ooInetHTTPSProxyName", deadProxyHost),
         ("/org.openoffice.Inet/Settings", "ooInetHTTPSProxyPort", "\(deadProxyPort)"),
         ("/org.openoffice.Inet/Settings", "ooInetNoProxy", ""),
         ("/org.openoffice.Office.Common/Security/Scripting", "BlockUntrustedRefererLinks", "true"),
         ("/org.openoffice.Office.Common/Security/Scripting", "DisableMacrosExecution", "true"),
         ("/org.openoffice.Office.Common/Security/Scripting", "DisableActiveContent", "true"),
         // Writer: 0 always, 1 on request, 2 never. Calc: 0 always, 1 never, 2 on request.
         ("/org.openoffice.Office.Writer/Content/Update", "Link", "2"),
         ("/org.openoffice.Office.Calc/Content/Update", "Link", "1")]
    }

    static var xcu: String {
        var s = """
        <?xml version="1.0" encoding="UTF-8"?>
        <oor:items xmlns:oor="http://openoffice.org/2001/registry" xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">

        """
        for (path, name, value) in settings {
            let v = value.isEmpty ? "<value/>" : "<value>\(value)</value>"
            s += "<item oor:path=\"\(path)\"><prop oor:name=\"\(name)\" oor:op=\"fuse\">\(v)</prop></item>\n"
        }
        return s + "</oor:items>\n"
    }

    /// Development builds only: make the write fail (refusal test).
    static var failWriteForTesting: Bool {
        PackSeams.isDev && PackSeams.env("BRIGLIA_PACK_TEST_OFFICE_PROFILE_FAIL") != nil
    }

    /// Writes the file into `profile/user/` (created 0700 when absent).
    /// Returns nil on success, else why not.
    static func write(profile: URL) -> String? {
        if failWriteForTesting { return "profile write failed (test seam)" }
        let user = profile.appendingPathComponent("user", isDirectory: true)
        if mkdir(user.path, 0o700) != 0 && errno != EEXIST { return "cannot create \(user.path): errno \(errno)" }
        let file = user.appendingPathComponent("registrymodifications.xcu")
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return "cannot create \(file.path): errno \(errno)" }
        let data = Array(xcu.utf8)
        var off = 0
        var failure: String?
        while off < data.count {
            let n = data[off...].withUnsafeBytes { rawWrite(fd, $0.baseAddress, $0.count) }
            if n <= 0 { failure = "write failed: errno \(errno)"; break }
            off += n
        }
        if close(fd) != 0, failure == nil { failure = "close failed: errno \(errno)" }
        if failure != nil { unlink(file.path) }
        return failure
    }

    private static func rawWrite(_ fd: Int32, _ p: UnsafeRawPointer?, _ n: Int) -> Int {
        #if canImport(Glibc)
        return Glibc.write(fd, p, n)
        #else
        return Darwin.write(fd, p, n)
        #endif
    }
}
