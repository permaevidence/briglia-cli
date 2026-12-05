import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Files Briglia writes into a payload (toolchain M3)
//
// The fonts pack carries a Briglia-written `fonts.conf` (plan §4.8) beside
// the font files. Its text is compiled into the pin, its SHA-256 is part of
// the pin identity, and it is a recorded member: the member comparison, the
// read-only step, `fix` and readiness treat it like an extracted file. It is
// written after extraction and before validation, as a new file only: a name
// an archive already placed is refused (the pin would be ambiguous).

enum PackGeneratedFiles {
    static func write(_ files: [PackGeneratedFile], into gen: URL) throws {
        var seen = Set<String>()
        for f in files {
            guard PackGeneratedFile.validPath(f.path), seen.insert(f.path).inserted else {
                throw PackRecipeFailure(step: .unpack, cause: .store_error,
                                        details: ["reason": "the pin names an unusable file to write: \(f.path)"])
            }
            let url = gen.appendingPathComponent(f.path)
            try PackFS.contain(url)
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard fd >= 0 else {
                let e = errno
                throw PackRecipeFailure(step: .unpack, cause: e == EEXIST ? .archive_unsafe : .store_error,
                                        details: ["reason": e == EEXIST
                                                  ? "an archive already placed \(f.path), which Briglia writes itself"
                                                  : "could not write \(f.path): \(String(cString: strerror(e)))"])
            }
            let data = Data(f.text.utf8)
            let ok = data.withUnsafeBytes { buf -> Bool in
                var off = 0
                while off < buf.count {
                    let n = Foundation.write(fd, buf.baseAddress! + off, buf.count - off)
                    if n < 0 { if errno == EINTR { continue }; return false }
                    off += n
                }
                return fsync(fd) == 0
            }
            close(fd)
            guard ok else {
                throw PackRecipeFailure(step: .unpack, cause: .store_error, details: ["reason": "could not write \(f.path)"])
            }
        }
    }
}
