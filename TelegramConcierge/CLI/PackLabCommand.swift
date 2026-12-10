import ArgumentParser
import Foundation

/// Development builds only: a lab's local pack source (the Mac app's B2
/// lab). Writes two minimal packs, one of the `setup` layer and one of
/// `infra`, each a command that prints `ok` and passes its own self-test,
/// as `.tar.gz` artifacts in `<dir>/artifacts/`, and the pin table that
/// points at them, `<dir>/pins.json`, with their sizes and SHA-256. Serve
/// `<dir>/artifacts/` at `--base` (a loopback http address: the pack
/// downloader takes plain http only from a loopback host, and only in a
/// development build), and run the CLI with
/// `BRIGLIA_PACK_TEST_PINS=<dir>/pins.json`: `setup-api packs.setup` then
/// installs them, and nothing reaches the real packs, Homebrew or apt.
struct PackLabCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__pack-lab",
        abstract: "Write a lab's minimal setup and infra packs and their pin table (development builds only).",
        shouldDisplay: false)

    @Option(help: "Folder to write `artifacts/` and `pins.json` into (created; must be empty or absent).")
    var dir: String

    @Option(help: "Where `artifacts/` will be served: http://127.0.0.1:<port> or http://[::1]:<port>.")
    var base: String

    func run() throws {
        guard adaCLIVersion.hasSuffix("-dev") else {
            print("✖ __pack-lab: development build required")
            throw ExitCode(1)
        }
        guard let c = URLComponents(string: base), c.scheme == "http", let host = c.host, let port = c.port,
              (1...65535).contains(port), c.user == nil, c.password == nil,
              ["127.0.0.1", "::1", "[::1]"].contains(host), c.query == nil, c.fragment == nil,
              c.percentEncodedPath.isEmpty || c.percentEncodedPath == "/" else {
            print("✖ --base must be http://127.0.0.1:<port> or http://[::1]:<port>")
            throw ExitCode(64)
        }
        guard let platform = PackPlatform.current else {
            print("✖ this computer has no pack platform")
            throw ExitCode(1)
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: dir)
        if fm.fileExists(atPath: root.path), !((try? fm.contentsOfDirectory(atPath: root.path)) ?? ["?"]).isEmpty {
            print("✖ \(root.path) is not empty")
            throw ExitCode(1)
        }
        let artifacts = root.appendingPathComponent("artifacts", isDirectory: true)
        try fm.createDirectory(at: artifacts, withIntermediateDirectories: true)
        let served = base.hasSuffix("/") ? String(base.dropLast()) : base
        var pins: [PackPin] = []
        for (id, layer, name) in [("lab-setup", "setup", "Lab setup pack"), ("lab-infra", "infra", "Lab infra pack")] {
            let script = "#!/bin/sh\necho ok \"$@\"\n"
            let tgz = try PacksTar.tgz([.dir("\(id)-1.0"), .dir("\(id)-1.0/bin"), .file("\(id)-1.0/bin/\(id)", script, mode: 0o755)])
            let file = artifacts.appendingPathComponent("\(id).tar.gz")
            try tgz.write(to: file)
            var pp = PackPlatformPin(provider: .private)
            pp.installedBytes = 1 << 20
            pp.peakBytes = 8 << 20
            pp.artifacts = [PackArtifact(name: "\(id).tar.gz", urls: ["\(served)/\(id).tar.gz"], sha256: RuntimeFS.sha256(tgz),
                                         size: Int64(tgz.count), kind: "tar.gz", extract: [PackExtract(from: "\(id)-1.0/", to: "")])]
            pp.commands = [PackCommand(name: id, member: "bin/\(id)")]
            var pin = PackPin(id: id, version: "1.0")
            pin.names = ["en": name, "it": name]
            pin.layer = layer
            pin.selfTest = PackSelfTestSpec(timeoutSeconds: 30, steps: [.init(argv: ["bin/\(id)", "selftest"], stdoutContains: ["ok selftest"])])
            pin.platforms[platform.rawValue] = pp
            pins.append(pin)
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(pins).write(to: root.appendingPathComponent("pins.json"))
        print("✔ wrote \(pins.count) packs for \(platform.rawValue) to \(artifacts.path)")
        print("  serve that folder at \(served)/ and run the CLI with BRIGLIA_PACK_TEST_PINS=\(root.appendingPathComponent("pins.json").path)")
    }
}
