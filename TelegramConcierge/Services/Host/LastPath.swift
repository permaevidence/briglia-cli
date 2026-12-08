import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The tool folders this assistant last ran with outside a host:
/// `<data root>/host/last-path.json`, `{"schema":1,"entries":[…],"dropped":n,"at":…}`.
///
/// A chat or daemon that was NOT started by a host records the `PATH` it
/// inherited, once at start (after an in-place restart too: the value is the
/// same). A managing program that later takes this assistant over builds the
/// `PATH` it gives Briglia from this record, without running anything. A
/// start under a host never writes it: what a host passed is not what the
/// user's Terminal had.
///
/// Only cleaned entries are stored, and of what was discarded only the
/// number, never the text.
enum LastPath {
    static let maxEntries = 64
    static let maxEntryBytes = 1024
    static let maxTotalBytes = 8 * 1024

    struct Cleaned: Equatable {
        var entries: [String] = []
        var dropped = 0
    }

    /// Whether anyone can write to the folder while it has no sticky bit.
    /// A folder that does not exist (or cannot be examined) is not that.
    static func openToEveryone(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0 else { return false }
        // Write permission for "others" (0002) without the sticky bit (01000).
        return info.st_mode & 0o002 != 0 && info.st_mode & 0o1000 == 0
    }

    /// Split on `:`; keep absolute paths only (an empty entry or `.` goes);
    /// drop an entry longer than 1024 bytes or with a control character;
    /// drop a folder anyone can write to that has no sticky bit; drop
    /// duplicates, keeping the first; at most 64 entries and 8 KB.
    static func clean(_ raw: String, openToEveryone: (String) -> Bool = LastPath.openToEveryone) -> Cleaned {
        var out = Cleaned()
        var seen = Set<String>()
        var total = 0
        for piece in raw.split(separator: ":", omittingEmptySubsequences: false) {
            let entry = String(piece)
            let bytes = entry.utf8.count
            let keep = entry.hasPrefix("/") && bytes <= maxEntryBytes
                && !entry.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || ($0.value >= 0x80 && $0.value <= 0x9F) })
                && !seen.contains(entry) && !openToEveryone(entry)
                && out.entries.count < maxEntries && total + bytes + 1 <= maxTotalBytes
            if keep {
                seen.insert(entry)
                out.entries.append(entry)
                total += bytes + 1
            } else {
                out.dropped += 1
            }
        }
        return out
    }

    static func payload(_ cleaned: Cleaned, now: Int) -> [String: Any] {
        ["schema": 1, "entries": cleaned.entries, "dropped": cleaned.dropped, "at": now]
    }

    /// At the start of chat or daemon, once the instance lease is held (a
    /// start that was refused records nothing). Best effort.
    @discardableResult
    static func recordAtStart(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard !HostContext.hostVariablePresent, environment[HostContext.hostKey] == nil,
              environment[HostContext.inheritedKey] == nil, environment[HostContext.nonceKey] == nil,
              let raw = environment["PATH"] else { return false }
        let object = payload(clean(raw), now: Int(Date().timeIntervalSince1970))
        // (A `host` folder or a record that is a link is left alone, and
        // nothing is recorded: see `HostFiles.write`.)
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              (try? HostFiles.write(data, to: HostFiles.lastPath)) != nil else { return false }
        return true
    }
}
