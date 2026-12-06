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

    /// nil on a platform the toolchain does not cover, Ubuntu Touch
    /// included (owner decision 2026-12-04: the requirement layer is inert
    /// there; no launchers, no packs).
    static var current: PackPlatform? { detected }

    private static let detected: PackPlatform? = {
        #if os(macOS) && arch(arm64)
        return .macosArm64
        #elseif os(Linux) && arch(x86_64)
        return AgentServiceSupport.isUbuntuTouch() ? nil : .linuxX64
        #elseif os(Linux) && arch(arm64)
        return AgentServiceSupport.isUbuntuTouch() ? nil : .linuxArm64
        #else
        return nil
        #endif
    }()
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

/// A command a launcher exposes (§6.5): `binDir/<name>` runs `<member>` of
/// the selected generation through `__pack-run`, with `env` added (recipe
/// settings such as `FONTCONFIG_FILE`; `{gen:<pack>}` names a generation).
struct PackCommand: Codable, Equatable, Sendable {
    var name: String
    var member: String
    var env: [String: String] = [:]
    /// Set only when the variable is unset in the caller's environment
    /// (the python wrapper's `SSL_CERT_FILE`, §4.2).
    var envDefault: [String: String] = [:]

    init(name: String, member: String, env: [String: String] = [:], envDefault: [String: String] = [:]) {
        self.name = name; self.member = member; self.env = env; self.envDefault = envDefault
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        member = try c.decode(String.self, forKey: .member)
        env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        envDefault = try c.decodeIfPresent([String: String].self, forKey: .envDefault) ?? [:]
    }

    /// Launcher file names: plain, never a path or a dot file.
    static func validName(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first, first != ".", s.count <= 64 else { return false }
        return s.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_" || $0 == "." || $0 == "+"
        }
    }
}

/// A file Briglia writes into the payload itself (toolchain M3: the fonts
/// pack's `fonts.conf`, §4.8). Its text is compiled in, its SHA-256 is part
/// of the pin identity, and it is a recorded member like any extracted file.
/// Only plain top-level names; the installer refuses to overwrite anything.
struct PackGeneratedFile: Codable, Equatable, Sendable {
    var path: String
    var text: String

    static func validPath(_ s: String) -> Bool {
        PackCommand.validName(s) && s != "." && s != ".."
    }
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
    /// A payload of thousands of files (the Linux LibreOffice pack, plan
    /// §32.3) is pinned by the digest of its member list instead of the list
    /// (`PackPayload.membersDigest`); `members` is then empty.
    var membersDigest: String?
    var memberCount: Int?
    /// python only: SHA-256 of the embedded requirements.lock (§4.2).
    var lockSha256: String?
    /// python only: the lock itself, compiled in. The installer re-hashes it
    /// against `lockSha256` and passes only that copy to pip; the resource
    /// bundle's mutable lock is never consulted for the pack.
    var lockText: String?
    /// `distro` providers: every tool `PlatformBinary.find` must resolve (§6.2 item 5).
    var distroBinaries: [String] = []
    var acceptsPrevious: [PackPreviousPin] = []
    /// Launcher commands (§6.5); not part of the pin identity (they name
    /// members, they do not shape the payload), but part of the table digest.
    var commands: [PackCommand] = []
    /// Files the installer writes into the payload (toolchain M3); part of
    /// the pin identity (path and SHA-256 of the text).
    var generated: [PackGeneratedFile] = []

    init(provider: PackProvider) { self.provider = provider }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        provider = try c.decode(PackProvider.self, forKey: .provider)
        installedBytes = try c.decodeIfPresent(Int64.self, forKey: .installedBytes) ?? 0
        peakBytes = try c.decodeIfPresent(Int64.self, forKey: .peakBytes) ?? 0
        recipe = try c.decodeIfPresent(Int.self, forKey: .recipe) ?? 1
        artifacts = try c.decodeIfPresent([PackArtifact].self, forKey: .artifacts) ?? []
        members = try c.decodeIfPresent([PackMember].self, forKey: .members) ?? []
        membersDigest = try c.decodeIfPresent(String.self, forKey: .membersDigest)
        memberCount = try c.decodeIfPresent(Int.self, forKey: .memberCount)
        lockSha256 = try c.decodeIfPresent(String.self, forKey: .lockSha256)
        lockText = try c.decodeIfPresent(String.self, forKey: .lockText)
        distroBinaries = try c.decodeIfPresent([String].self, forKey: .distroBinaries) ?? []
        acceptsPrevious = try c.decodeIfPresent([PackPreviousPin].self, forKey: .acceptsPrevious) ?? []
        commands = try c.decodeIfPresent([PackCommand].self, forKey: .commands) ?? []
        generated = try c.decodeIfPresent([PackGeneratedFile].self, forKey: .generated) ?? []
    }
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
    /// lockSha256 (python only), generated:[{path, sha256}] (only when the
    /// pin writes files, M3)}`. nil when the platform has no private pin.
    func digest(for p: PackPlatform) -> String? {
        guard let pp = platform(p), pp.provider == .private else { return nil }
        return PackPin.identityDigest(pack: id, version: version, triple: p.rawValue,
                                      recipe: pp.recipe, artifacts: pp.artifacts, lockSha256: pp.lockSha256,
                                      generated: pp.generated)
    }

    static func identityDigest(pack: String, version: String, triple: String, recipe: Int,
                               artifacts: [PackArtifact], lockSha256: String?, generated: [PackGeneratedFile] = []) -> String {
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
        if !generated.isEmpty {
            obj["generated"] = .array(generated.map {
                .object(["path": .string($0.path), "sha256": .string(RuntimeFS.sha256(Data($0.text.utf8)))])
            })
        }
        return PackCanonicalJSON.sha256Hex(.object(obj))
    }

    /// Pack IDs are folder names directly under the store root: lower-case
    /// letters, digits and `-`, and never one of the store's own entries.
    static let reservedIDs: Set<String> = ["pinned", "derived", "reservations", "tmp", "macapps"]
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
                if !pp.commands.isEmpty {
                    o["commands"] = .array(pp.commands.map { cmd in
                        var e: [String: PackJSONValue] = ["name": .string(cmd.name), "member": .string(cmd.member),
                                                          "env": .object(cmd.env.mapValues { .string($0) })]
                        if !cmd.envDefault.isEmpty { e["envDefault"] = .object(cmd.envDefault.mapValues { .string($0) }) }
                        return .object(e)
                    })
                }
                plats[p.rawValue] = .object(o)
            }
            return .object(["id": .string(pin.id), "version": .string(pin.version),
                            "dependsOn": .array(pin.dependsOn.map { .string($0) }), "platforms": .object(plats)])
        }
        return PackCanonicalJSON.sha256Hex(.object(["format": .int(1), "pins": .array(entries)]))
    }

    /// The compiled table of this binary (`PackPins.generated.swift`, written
    /// by `scripts/toolchain_pins.py` from `packs/packs.json`); development
    /// builds may inject a table for tests (`BRIGLIA_PACK_TEST_PINS`, §11.2).
    static var compiled: PackPinTable {
        if let path = PackSeams.env("BRIGLIA_PACK_TEST_PINS"),
           let data = FileManager.default.contents(atPath: path),
           let pins = try? JSONDecoder().decode([PackPin].self, from: data) {
            return PackPinTable(pins: pins)
        }
        return generated.table
    }

    /// The generated table, decoded once. A table that does not decode, or
    /// whose digest differs from the one the generator computed, is never
    /// used: the binary then has no pins (and `briglia doctor` says why).
    static let generated: (table: PackPinTable, problem: String?) = decodeGenerated(
        json: PackPinsGenerated.pinsJSON, sha256: PackPinsGenerated.pinsSha256, tableDigest: PackPinsGenerated.tableDigest)

    static func decodeGenerated(json: String, sha256: String, tableDigest: String,
                                platform: PackPlatform? = PackPlatform.current) -> (table: PackPinTable, problem: String?) {
        let data = Data(json.utf8)
        guard RuntimeFS.sha256(data) == sha256 else {
            return (PackPinTable(pins: [], platform: platform), "the compiled pin table does not match its recorded SHA-256")
        }
        let pins: [PackPin]
        do { pins = try JSONDecoder().decode([PackPin].self, from: data) } catch {
            return (PackPinTable(pins: [], platform: platform), "the compiled pin table does not decode: \(error)")
        }
        let table = PackPinTable(pins: pins, platform: platform)
        guard table.digest == tableDigest else {
            return (PackPinTable(pins: [], platform: platform), "the compiled pin table's digest differs from the generator's")
        }
        return (table, nil)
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
