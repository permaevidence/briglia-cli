import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Where the official apps come from (plan §26.3, §28.1)
//
// Compiled into the release; upstream hosts only (§28.1 item 2). Chrome is
// Google's moving "latest" download: no hash, only a size range, and trust
// rests on Google's signature of the disk image, the strict signature of the
// copied app and Apple's notarization (stapled). LibreOffice is pinned: exact
// size and SHA-256 (TDF's GPG signature is checked in CI at pin time), first
// from TDF's current-release path, then from the archive (§28.1 item 3).

struct MacAppSource: Codable, Equatable, Sendable {
    var app: MacAppID
    /// In order; https only (loopback http in development builds).
    var urls: [String]
    /// Pinned download (LibreOffice): exact size and SHA-256.
    var size: Int64?
    var sha256: String?
    /// Moving download (Chrome): the allowed size range, no hash.
    var sizeMin: Int64?
    var sizeMax: Int64?
    /// The pinned app version (LibreOffice); nil for the moving Chrome.
    var version: String?
    /// The disk image's own signature, checked before it is attached
    /// (Chrome: Google's Team ID). nil = the image is not signed (LibreOffice:
    /// its hash pins it).
    var imageRequirement: String?
    /// Checked after the strict signature check of the copied app.
    var notarization: String
    /// true: one requirement "<app requirement> and <notarization>" (Chrome,
    /// stapled ticket); false: `notarization` alone, as a separate check
    /// (LibreOffice: Apple's online lookup; any failure refuses).
    var notarizationCombined: Bool
    /// Reservation: the largest download plus the largest installed app
    /// (the disk check adds its 500 MB margin, §10).
    var downloadBytes: Int64
    var installedBound: Int64
    /// CPU architectures the pinned download runs on; nil = universal.
    var architectures: [String]?
    /// The only hosts the download and every redirect may use (Chrome:
    /// Google's; nil = any https host, the hash pins the file).
    var hosts: [String]? = nil

    var downloadSize: PackDownloadSize? {
        if let size, sha256 != nil { return .exact(size) }
        if let lo = sizeMin, let hi = sizeMax, lo > 0, lo <= hi { return .range(lo...hi) }
        return nil
    }

    /// Identifies this exact source (a refusal belongs to it, §7.3): a new
    /// LibreOffice pin starts with no refusal.
    var digest: String {
        // Typed one by one: Linux's type checker gives up on the single literal.
        let sizeText: String = size.map { String($0) } ?? "-"
        let minText: String = sizeMin.map { String($0) } ?? "-"
        let maxText: String = sizeMax.map { String($0) } ?? "-"
        let parts: [String] = [app.rawValue, urls.joined(separator: " "), sizeText, sha256 ?? "-",
                               minText, maxText, version ?? "-", imageRequirement ?? "-"]
        return RuntimeFS.sha256(Data(parts.joined(separator: "\n").utf8))
    }

    static let chromeURL = "https://dl.google.com/chrome/mac/universal/stable/GGRO/googlechrome.dmg"

    static let chrome = MacAppSource(
        app: .chrome, urls: [chromeURL], size: nil, sha256: nil, sizeMin: 100_000_000, sizeMax: 600_000_000, version: nil,
        imageRequirement: #"anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV""#,
        notarization: "notarized", notarizationCombined: true,
        downloadBytes: 600_000_000, installedBound: 1_200_000_000, architectures: nil, hosts: ["dl.google.com"])

    static let libreoffice = MacAppSource(
        app: .libreoffice,
        urls: ["https://download.documentfoundation.org/libreoffice/stable/26.8.3/mac/aarch64/LibreOffice_26.8.3_MacOS_aarch64.dmg",
               "https://downloadarchive.documentfoundation.org/libreoffice/old/26.8.3.1/mac/aarch64/LibreOffice_26.8.3.1_MacOS_aarch64.dmg"],
        size: 300_731_117, sha256: "66524a2350123ab7dfd48c76be86f3e8e371fb2e2acb606cd0e734e9aa455454",
        sizeMin: nil, sizeMax: nil, version: "26.8.3.1",
        imageRequirement: nil, notarization: "notarized", notarizationCombined: false,
        downloadBytes: 300_731_117, installedBound: 1_300_000_000, architectures: ["arm64"])

    static func production(_ id: MacAppID) -> MacAppSource {
        switch id {
        case .chrome: return .chrome
        case .libreoffice: return .libreoffice
        }
    }

    /// The release's source; `-dev` builds may substitute fixtures.
    static func compiled(_ id: MacAppID) -> MacAppSource {
        if let o = MacAppSeams.overrides?.install?.sources?[id.rawValue] { return o }
        return production(id)
    }
}

/// The dev-only install part of the `BRIGLIA_PACK_TEST_MACAPPS` seam file.
struct MacAppInstallSeam: Codable, Equatable {
    /// Stands in for `~/Applications`. With the seam set and this absent,
    /// every install is refused: a selftest never writes the real folder.
    var applicationsDir: String?
    /// Stands in for `~/Library/Caches/briglia-install`.
    var stagingDir: String?
    var sources: [String: MacAppSource]?
    /// Stands in for this Mac's CPU architecture.
    var architecture: String?
    /// Stands in for the free space of the install volume.
    var freeBytes: Int64? = nil
}

enum MacAppInstallPaths {
    /// The real home (getpwuid, not `$HOME`).
    static func realHome() -> String {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { return String(cString: dir) }
        return NSHomeDirectory()
    }

    /// `~/Applications`, or nil when a development seam is set without an
    /// install folder (fail closed).
    static var applicationsDir: String? {
        if let seam = MacAppSeams.overrides { return seam.install?.applicationsDir }
        return MacAppDetector.userApplicationsDir()
    }

    /// `~/Library/Caches/briglia-install`: same volume as `~/Applications`,
    /// outside it (§26.3).
    static var stagingRoot: String? {
        if let seam = MacAppSeams.overrides { return seam.install?.stagingDir }
        return realHome() + "/Library/Caches/briglia-install"
    }

    static var architecture: String {
        if let a = MacAppSeams.overrides?.install?.architecture { return a }
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }
}
