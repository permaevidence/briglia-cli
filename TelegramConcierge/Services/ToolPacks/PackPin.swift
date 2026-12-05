import Foundation

// MARK: - Pack pins (private toolchain plan v7.1 §4.1, §5.1)
//
// M1a defines the pin MODEL and its identity (the canonical digest that
// names every store folder). The compiled table itself
// (`PackPins.generated.swift`, written by `scripts/toolchain_pins.py`) comes
// with M1c; until then the table is empty in every build, and selftests
// inject their own pins.

/// The three platforms the CLI ships (plan §0). Ubuntu Touch is out of scope
/// (owner decision 2026-12-04): there the requirement layer is inert and no
/// platform value exists for it.
enum PackPlatform: String, Codable, CaseIterable, Sendable {
    case macosArm64 = "macos-arm64"
    case linuxX64 = "linux-x64"
    case linuxArm64 = "linux-arm64"

    /// nil on a platform the toolchain does not cover.
    static var current: PackPlatform? {
        #if os(macOS) && arch(arm64)
        return .macosArm64
        #elseif os(Linux) && arch(x86_64)
        return .linuxX64
        #elseif os(Linux) && arch(arm64)
        return .linuxArm64
        #else
        return nil
        #endif
    }
}

enum PackProvider: String, Codable, Sendable {
    case `private`, distro, unsupported
}

/// One file the pack contains (`members[{path, type, size, sha256, linkTarget}]`).
struct PackMember: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case file, dir, symlink }
    var path: String
    var type: Kind
    var size: Int64?
    var sha256: String?
    var linkTarget: String?
}

struct PackExtract: Codable, Equatable, Sendable {
    var from: String
    var to: String
}

struct PackArtifact: Codable, Equatable, Sendable {
    var name: String
    var urls: [String]
    var sha256: String
    var size: Int64
    var kind: String          // tar.gz | zip | dmg | deb-tarball
    var extract: [PackExtract]
}

/// A previous pin this release accepts while its own pin downloads (§5.3).
struct PackPreviousPin: Codable, Equatable, Sendable {
    var version: String
    var digest: String
}

/// What one platform needs of a pack.
struct PackPlatformPin: Codable, Equatable, Sendable {
    var provider: PackProvider
    var installedBytes: Int64 = 0
    var peakBytes: Int64 = 0
    var recipe: Int = 1
    var artifacts: [PackArtifact] = []
    /// Empty for python: its members are recorded at install time (§4.2).
    var members: [PackMember] = []
    /// python only: SHA-256 of the embedded requirements.lock (§4.2).
    var lockSha256: String?
    /// `distro` providers: every tool `PlatformBinary.find` must resolve (§6.2 item 5).
    var distroBinaries: [String] = []
    var acceptsPrevious: [PackPreviousPin] = []
}

struct PackPin: Codable, Equatable, Sendable {
    var id: String
    var version: String
    var names: [String: String] = [:]
    var licence: String = ""
    var layer: String = "setup"        // infra | setup | onDemand
    var scope: String = "load"         // load | render
    var exposure: String = "briglia-output"
    var dependsOn: [String] = []
    var platforms: [String: PackPlatformPin] = [:]
    /// The pre-publication self-test (§7.4); not part of the pin identity
    /// (it checks the payload, it does not shape it).
    var selfTest: PackSelfTestSpec?

    func platform(_ p: PackPlatform) -> PackPlatformPin? { platforms[p.rawValue] }

    /// The pin identity (§4.1 "Pin identity"): SHA-256 of the canonical JSON
    /// `{pack, version, triple, recipe, artifacts:[{sha256, kind, extract}],
    /// lockSha256 (python only)}`. nil when the platform has no private pin.
    func digest(for p: PackPlatform) -> String? {
        guard let pp = platform(p), pp.provider == .private else { return nil }
        return PackPin.identityDigest(pack: id, version: version, triple: p.rawValue,
                                      recipe: pp.recipe, artifacts: pp.artifacts, lockSha256: pp.lockSha256)
    }

    static func identityDigest(pack: String, version: String, triple: String, recipe: Int,
                               artifacts: [PackArtifact], lockSha256: String?) -> String {
        var obj: [String: PackJSONValue] = [
            "pack": .string(pack),
            "version": .string(version),
            "triple": .string(triple),
            "recipe": .int(Int64(recipe)),
            "artifacts": .array(artifacts.map { a in
                .object([
                    "sha256": .string(a.sha256),
                    "kind": .string(a.kind),
                    "extract": .array(a.extract.map { .object(["from": .string($0.from), "to": .string($0.to)]) }),
                ])
            }),
        ]
        if let lockSha256 { obj["lockSha256"] = .string(lockSha256) }
        return PackCanonicalJSON.sha256Hex(.object(obj))
    }

    /// Pack IDs are folder names directly under the store root: lower-case
    /// letters, digits and `-`, and never one of the store's own entries.
    static let reservedIDs: Set<String> = ["pinned", "derived", "reservations", "tmp"]
    static func validID(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first, ("a"..."z").contains(first), s.count <= 40,
              !reservedIDs.contains(s) else { return false }
        return s.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// Versions never contain `-` or `/`, so `<version>-<pin32>-g<N>` parses
    /// back unambiguously.
    static func validVersion(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first, s.count <= 40,
              ("0"..."9").contains(first) || ("a"..."z").contains(first) || ("A"..."Z").contains(first) else { return false }
        return s.unicodeScalars.allSatisfy {
            ("0"..."9").contains($0) || ("a"..."z").contains($0) || ("A"..."Z").contains($0) || $0 == "." || $0 == "_" || $0 == "+"
        }
    }

    static func validDigest(_ s: String) -> Bool {
        s.count == 64 && s.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }
}

/// A binary's compiled pin table (M1c generates it; empty until then).
struct PackPinTable: Sendable {
    var pins: [PackPin]
    let platform: PackPlatform?

    init(pins: [PackPin], platform: PackPlatform? = PackPlatform.current) {
        self.pins = pins
        self.platform = platform
    }

    func pin(_ id: String) -> PackPin? { pins.first { $0.id == id } }

    /// The digest every launcher embeds (§6.4 "Release binding"): canonical
    /// JSON of every pack's id, version, per-platform pin digest and
    /// `acceptsPrevious` list, sorted by pack ID.
    var digest: String {
        let entries: [PackJSONValue] = pins.sorted { $0.id < $1.id }.map { pin in
            var plats: [String: PackJSONValue] = [:]
            for p in PackPlatform.allCases {
                guard let pp = pin.platform(p) else { continue }
                var o: [String: PackJSONValue] = ["provider": .string(pp.provider.rawValue)]
                if let d = pin.digest(for: p) { o["digest"] = .string(d) }
                o["acceptsPrevious"] = .array(pp.acceptsPrevious.map {
                    .object(["version": .string($0.version), "digest": .string($0.digest)])
                })
                if !pp.distroBinaries.isEmpty { o["distroBinaries"] = .array(pp.distroBinaries.map { .string($0) }) }
                plats[p.rawValue] = .object(o)
            }
            return .object(["id": .string(pin.id), "version": .string(pin.version),
                            "dependsOn": .array(pin.dependsOn.map { .string($0) }), "platforms": .object(plats)])
        }
        return PackCanonicalJSON.sha256Hex(.object(["format": .int(1), "pins": .array(entries)]))
    }

    /// The compiled table of this binary. Empty until M1c; development builds
    /// may inject a table for tests (`BRIGLIA_PACK_TEST_PINS`, §11.2).
    static var compiled: PackPinTable {
        if let path = PackSeams.env("BRIGLIA_PACK_TEST_PINS"),
           let data = FileManager.default.contents(atPath: path),
           let pins = try? JSONDecoder().decode([PackPin].self, from: data) {
            return PackPinTable(pins: pins)
        }
        return PackPinTable(pins: [])
    }
}

/// A pin as found in the store: the folder prefix `<version>-<pin32>` plus
/// the full digest the `.complete` marker must carry.
struct PackPinRef: Codable, Equatable, Hashable, Sendable {
    var pack: String
    var version: String
    var digest: String
    var pin32: String { String(digest.prefix(32)) }
    var stem: String { "\(version)-\(pin32)" }
}
