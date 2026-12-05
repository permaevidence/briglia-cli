import Foundation

// MARK: - Official macOS apps (private toolchain plan v7.3 §26)
//
// On macOS there are no private `chromium` or `libreoffice` packs. Briglia
// uses the user's own Google Chrome (Browse and HTML→PDF) and LibreOffice.app
// (Office conversion), found by bundle id and verified by publisher (§26.2).
// When one is missing, the official app is installed into ~/Applications the
// first time a task needs it (§26.3, a later piece).
//
// This file holds the compiled identities. They are constants of the release:
// nothing at run time can widen them (the dev-only selftest seam can replace
// them in `-dev` builds only, §11.2).

enum MacAppID: String, CaseIterable, Codable, Sendable {
    case chrome
    case libreoffice
}

struct MacAppSpec: Equatable, Sendable {
    var id: MacAppID
    /// Folder name looked for in `/Applications` and `~/Applications`.
    var bundleName: String
    var bundleId: String
    var teamId: String
    /// The requirement every candidate must satisfy (deep, not strict:
    /// Google ships `com.apple.FinderInfo` on its bundle, §26.2).
    var requirement: String
    /// Plain-language name for chat lines and reports.
    var displayName: String

    static let chrome = MacAppSpec(
        id: .chrome, bundleName: "Google Chrome.app", bundleId: "com.google.Chrome", teamId: "EQHXZ8M8AV",
        requirement: #"identifier "com.google.Chrome" and anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV""#,
        displayName: "Google Chrome")

    static let libreoffice = MacAppSpec(
        id: .libreoffice, bundleName: "LibreOffice.app", bundleId: "org.libreoffice.script", teamId: "7P5S3ZLCN7",
        requirement: #"identifier "org.libreoffice.script" and anchor apple generic and certificate leaf[subject.OU] = "7P5S3ZLCN7""#,
        displayName: "LibreOffice")

    /// The release's compiled spec. Development builds may substitute
    /// fixture identities for the selftest (`BRIGLIA_PACK_TEST_MACAPPS`).
    static func compiled(_ id: MacAppID) -> MacAppSpec {
        if let o = MacAppSeams.overrides?.specs?[id.rawValue] { return o }
        return production(id)
    }

    static func production(_ id: MacAppID) -> MacAppSpec {
        switch id {
        case .chrome: return .chrome
        case .libreoffice: return .libreoffice
        }
    }
}

// MARK: - Test seams (development builds only)

/// `BRIGLIA_PACK_TEST_MACAPPS=<json file>` (honoured only when the version
/// ends in `-dev`, like every `BRIGLIA_PACK_TEST_*` seam): replaces the
/// application folders searched, turns the LaunchServices lookup off and may
/// replace the specs with fixture identities. Selftests never look at the
/// real `/Applications` or `~/Applications`.
struct MacAppSeamFile: Codable, Equatable {
    var roots: [String]?
    var launchServices: Bool?
    var specs: [String: MacAppSpec]?
    /// Chrome / LibreOffice safe minimums (the signed advisory's job, M6).
    var floors: [String: String]?
    /// Extra proven (engine, version, isolationConfigId) pairs (§26.4, §27.3).
    var proven: [HTMLPDFProven]?
    /// Install folders and download sources (§26.3, B3).
    var install: MacAppInstallSeam?
}

extension MacAppSpec: Codable {}

enum MacAppSeams {
    static let key = "BRIGLIA_PACK_TEST_MACAPPS"

    /// nil when the seam is not set (or not honoured). A set but unreadable
    /// seam fails closed: no folders, no LaunchServices, production specs.
    static var overrides: MacAppSeamFile? {
        guard let path = PackSeams.env(key) else { return nil }
        guard let data = FileManager.default.contents(atPath: path),
              let file = try? JSONDecoder().decode(MacAppSeamFile.self, from: data) else {
            return MacAppSeamFile(roots: [], launchServices: false, specs: nil, floors: nil, proven: nil)
        }
        return file
    }
}
