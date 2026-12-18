import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The builder knows nothing about expected results. Each write gets a distinct
/// timestamp so newest-first comparisons never depend on directory walk order.
final class DiscoveryFixtures {
    let base: URL
    let fm = FileManager.default
    let secret = "SynthLeft9824SynthRight6735"
    private var stamp: TimeInterval = 1_700_000_000

    init() throws {
        base = URL(fileURLWithPath: "/tmp/discovery-" + UUID().uuidString, isDirectory: true)
            .resolvingSymlinksInPath()
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    func url(_ name: String) -> URL { base.appendingPathComponent(name) }

    func write(_ name: String, _ bytes: Data, executable: Bool = false) throws {
        let file = url(name)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: stamp),
                              .posixPermissions: executable ? 0o700 : 0o600], ofItemAtPath: file.path)
        stamp -= 2
    }

    func text(_ name: String, _ value: String) throws {
        try write(name, Data(value.utf8))
    }

    func prepareRG() throws {
        guard let path = ProcessInfo.processInfo.environment["DISCOVERY_TEST_RG"], path.hasPrefix("/"),
              let platform = PackPlatform.current,
              let pin = PackPinTable.generated.table.pin("ripgrep")?.platform(platform),
              let hash = pin.members.first(where: { $0.path == "rg" })?.sha256 else {
            throw PackStoreError("Set DISCOVERY_TEST_RG to the absolute path of the pinned rg executable")
        }
        let source = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard RuntimeFS.kind(source.path) == .regular else { throw PackStoreError("Expected a regular rg file") }
        let copy = url("pinned-rg")
        try fm.copyItem(at: source, to: copy)
        guard RuntimeFS.kind(copy.path) == .regular, RuntimeFS.sha256(file: copy) == hash,
              chmod(copy.path, 0o700) == 0 else {
            throw PackStoreError("DISCOVERY_TEST_RG does not match the compiled platform pin")
        }
    }

    func build() throws {
        for name in ["Root.swift", "Services/Same.swift", "Views/Same.swift", "Services/Sub/Same.swift"] {
            try text("tree/" + name, "HIT\n")
        }
        try text("tree/other.txt", "OTHER\n")
        try fm.createSymbolicLink(at: url("alias"), withDestinationURL: url("tree"))
        guard mkfifo(url("fifo").path, 0o600) == 0 else { throw PackStoreError("mkfifo failed") }
        try fm.createSymbolicLink(at: url("fifo-link"), withDestinationURL: url("fifo"))

        // Minimal empty Git repository, including HEAD, object store and refs.
        // No git executable, global templates, hooks or user identity needed.
        for dir in ["objects", "refs/heads", "refs/tags"] {
            try fm.createDirectory(at: url("repo/.git/" + dir), withIntermediateDirectories: true)
        }
        try text("repo/.git/HEAD", "ref: refs/heads/main\n")
        try text("repo/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n")
        try text("repo/.gitignore", "Ignored.swift\nKeep.swift\n!Keep.swift\n")
        try text("repo/sub/.gitignore", "/*.swift\n!/Reopen.swift\n")
        for name in ["Ordinary.swift", "Ignored.swift", "Keep.swift", "sub/Nested.swift",
                     "sub/Reopen.swift", "Notes.txt", ".Hidden.swift", ".hidden/File.swift"] {
            try text("repo/" + name, "HIT\n")
        }
        for depth in ["", "sub/"] {
            for dir in [".git", "node_modules", "DerivedData", "build", "target", "venv", "out", "dist"] {
                try text("repo/\(depth)\(dir)/Ordinary.swift", "HIT\n")
            }
        }
        try text("outside/Escape.swift", "HIT\n")
        try fm.createSymbolicLink(at: url("repo/sub/escape"), withDestinationURL: url("outside"))
        try fm.createSymbolicLink(at: url("repo/sub/link.swift"), withDestinationURL: url("outside/Escape.swift"))
        try fm.createSymbolicLink(at: url("repo/sub/loop"), withDestinationURL: url("repo"))
        try text("plain/Visible.swift", "HIT\n")
        try text("plain/.gitignore", "Visible.swift\n")
        try text("conflict", "--glob=!*.swift\n--hidden\n--ignore-case\n")
        try text("repeat/hits", "HIT HIT\nskip\nHIT\n")
        try text("multi/sample", "one\ntwo\nHIT HIT\n")
        try text("lines/lf.txt", "before\nEND\n\nafter\n")
        try text("lines/crlf.txt", "before\r\nEND\r\n\r\nafter\r\n")
        try text("lines/mixed.txt", "before\nEND\r\n\nafter\r\n")
        try text("lines/no-final.txt", "before\nEND\n\nafter")
        try write("lines/empty.txt", Data())
        for name in ["notes:2026.txt", "line\nbreak.txt", "f:12:x-4-.txt"] {
            try text("odd/" + name, "before :12: -4-\nHIT :12: -4-\nafter -4- :12:\n")
        }
        try write("bytes/bad", Data([0xff, 0x61, 0xfe, 0x0a]) + Data("valid HIT\n".utf8))
        try text("bytes/good", "also HIT\n")
        try text("marker/safe", "HIT " + MarkerNeutralizer.reservedPrefix + "\n")
        try text("none/denied", "HIT\n")
        try text("some/denied", "HIT\n")
        try text("some/ok", "HIT\n")
        try text("some/visible.txt", "visible\n")
        try text("stream/list", "HIT\n")
        for i in 0..<150 { try text("cap/f\(i)", "HIT\n") }
        for i in 0..<510 { try text("large-cap/f\(i)", "HIT hard" + pad(100) + "\n") }
        try text("oversize/records", "HIT before\nHIT huge" + pad(4 * 1024 * 1024) + "\nHIT after\n")
        try buildLongLines()
    }

    private func pad(_ count: Int) -> String { String(repeating: "x", count: count) }

    private var million: String {
        // 999,899 characters before N, then six characters and 95 more.
        pad(999_894) + "left-NEEDLE-right" + pad(89)
    }

    private func buildLongLines() throws {
        func long(_ name: String, _ body: String, eol: String = "\n") throws {
            try text("long/" + name, "before" + eol + body + eol + "after" + eol)
        }
        try long("start", "NEEDLE-right" + pad(5000))
        try long("cut", pad(1992) + "left-NEEDLE-right" + pad(5000))
        try long("million", million)
        try long("unicode", String(repeating: "字", count: 3000) + "界🌿NEEDLE🍃語" + pad(4000), eol: "\r\n")
        try long("first", pad(3000) + "first-NEEDLE-here" + pad(4000) + "second-NEEDLE-there")
        try long("huge", "BEGIN" + String(repeating: "z", count: 4000) + "END")
        try long("secret", pad(1981) + "NEEDLE-" + secret + pad(4000))
        try long("chunk", pad(65_517) + secret + "-NEEDLE")
        try long("split", pad(65_522) + "left-🌿NEEDLE-right")
        try long("dense", String(repeating: "NEEDLE ", count: 20_000))
    }

    func buildStress(_ count: Int) throws {
        let bytes = Data((million + "\n").utf8)
        for i in 0..<count { try write("stress/f\(i)", bytes) }
    }
}
