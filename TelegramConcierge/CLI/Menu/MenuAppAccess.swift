import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The Briglia app opens `briglia menu` in a Terminal window while the
/// assistant is off. This process then has Terminal's access to files, which
/// says nothing about the app that will run the assistant. The app names its
/// own record in the environment, and the step "This computer" reads there
/// what the app last found. Read again on every look: the app may be given
/// the access while the page is open. Only shown, never a permission.
enum MenuAppAccess {
    static let recordKey = "BRIGLIA_MENU_APP_RECORD"

    /// nil: the app did not open this page. A record that cannot be read is
    /// not "full".
    static func full(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool? {
        guard let path = environment[recordKey], path.hasPrefix("/") else { return nil }
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 65_536,
              let data = try? handle.readToEnd(),
              let record = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return record["permissionsPassed"] as? String == "full"
    }
}
