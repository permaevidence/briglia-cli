import ArgumentParser
import BrigliaLink
import Foundation

/// Stages S2 and S3 of the phone channel (BrigliaLink crypto and protocol,
/// plan §14.1): runs the checks that live inside BrigliaLink. The protocol
/// groups need no file: both ends, their storage and the relays between
/// them are in memory. The crypto groups run against the vector files in
/// `BrigliaLink/Vectors`: the official BIP-340 and NIP-44 vectors, the RFC
/// 8439 ChaCha20 vectors, the worked examples of NIP-59 and NIP-17, and the
/// messages exchanged with a second implementation. BrigliaLink does no I/O, so this
/// command only hands it the files' bytes and prints the result.
///
/// State-free: it reads the vector files and nothing else, writes nothing,
/// opens no connection, and joins no assistant (exempt from member entry).
///
/// `--emit-wraps N` prints N gift wraps made with fresh system randomness
/// (and the throwaway keys that open them) as JSON, for
/// `scripts/phonelink_vectors.py live` and `cross-swift`, where the second
/// implementation opens them.
struct PhoneLinkSelftest: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__phonelink-selftest",
        abstract: "Internal: verify BrigliaLink against its test vectors.",
        shouldDisplay: false
    )

    @Option(name: .long, help: .hidden) var vectors: String?
    @Option(name: .long, help: .hidden) var only: String?
    @Option(name: .long, help: .hidden) var emitWraps: Int?

    func run() throws {
        if let emitWraps {
            print(BrigliaLinkSelfCheck.liveWraps(count: emitWraps, now: Int64(Date().timeIntervalSince1970)))
            return
        }
        let directory = URL(fileURLWithPath: vectors ?? "BrigliaLink/Vectors", isDirectory: true)
        var files: [String: [UInt8]] = [:]
        for name in BrigliaLinkSelfCheck.vectorFileNames {
            if let data = try? Data(contentsOf: directory.appendingPathComponent(name)) { files[name] = Array(data) }
        }
        // Everything else in the directory is handed over by name only, so
        // the `pins` group can refuse a file nobody pinned. Dot files (the
        // Finder's) are not vector files.
        var listingFailure: String?
        do {
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
            where files[name] == nil && !name.hasPrefix(".") {
                files[name] = []
            }
        } catch {
            // Readable files in a directory that cannot be listed: the
            // "no other file" check would pass without having looked.
            listingFailure = "\(type(of: error))"
        }
        if files.isEmpty {
            print("✖ no vector file found in \(directory.path) (pass --vectors <repository>/BrigliaLink/Vectors)")
            throw ExitCode(1)
        }
        let groups = only.map { $0.split(separator: ",").map(String.init) } ?? BrigliaLinkSelfCheck.groups
        var total = 0
        var failures = 0
        if groups.contains("pins") {
            total += 1
            if listingFailure != nil { failures += 1 }
            print("\(listingFailure == nil ? "✔" : "✖") PIN the vector directory can be listed\(listingFailure.map { " — \($0)" } ?? "")")
        }
        for group in groups {
            print("— \(group)")
            for check in BrigliaLinkSelfCheck.run(group: group, files: files) {
                total += 1
                if !check.ok { failures += 1 }
                print("\(check.ok ? "✔" : "✖") \(check.name)\(check.ok || check.detail.isEmpty ? "" : " — \(check.detail)")")
            }
        }
        if failures > 0 {
            print("\n\(failures) of \(total) phone link check(s) FAILED")
            throw ExitCode(1)
        }
        print("\nAll \(total) phone link checks passed")
    }
}
