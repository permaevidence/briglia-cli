import BrigliaLink
import Foundation
#if os(macOS)
import SystemConfiguration
#elseif canImport(Glibc)
import Glibc
#endif

/// What the user calls this computer. It is shown and identifies nothing:
/// the list of assistants that carries it goes only to the app on this
/// computer and, encrypted, to a paired phone.
enum ComputerName {
    #if os(macOS)
    static let fallback = "Mac"
    #else
    static let fallback = "Linux computer"
    #endif

    /// Read again for every list, so a new name arrives with the next one.
    /// Local system calls only: no program, no name server.
    static var current: String {
        #if os(macOS)
        let given = SCDynamicStoreCopyComputerName(nil, nil) as String?
        #else
        let given = pretty((try? String(contentsOfFile: "/etc/machine-info", encoding: .utf8)) ?? "")
        #endif
        var bytes = [CChar](repeating: 0, count: 256)
        let host = gethostname(&bytes, 255) == 0 ? bytes.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } : ""
        return shown(given: given, host: host)
    }

    static func shown(given: String?, host: String) -> String {
        if let name = given.map(cleaned), !name.isEmpty { return name }
        let short = cleaned(host.split(separator: ".").first.map(String.init) ?? "")
        return short.isEmpty || short.lowercased() == "localhost" ? fallback : short
    }

    /// `PRETTY_HOSTNAME` as `hostnamectl` writes it.
    static func pretty(_ machineInfo: String) -> String? {
        let key = "PRETTY_HOSTNAME="
        guard let line = machineInfo.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(key) }) else { return nil }
        var value = line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
        for quote in ["\"", "'"] where value.count >= 2 && value.hasPrefix(quote) && value.hasSuffix(quote) {
            value = String(value.dropFirst().dropLast())
            break
        }
        return value.replacingOccurrences(of: #"\\(.)"#, with: "$1", options: .regularExpression)
    }

    /// One line of at most 40 characters that every reader of a list takes.
    static func cleaned(_ raw: String) -> String {
        var line = ""
        for scalar in raw.unicodeScalars {
            if CharacterSet.newlines.contains(scalar) || scalar.properties.generalCategory == .control {
                line.append(" ")
            } else if !CharacterSet.controlCharacters.contains(scalar) {
                line.unicodeScalars.append(scalar)
            }
        }
        var name = String(line.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(40))
        while name.utf8.count > 256 { name.removeLast() }
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension ComputerDirectory {
    /// What to search for saved keys before a list leaves. The computer's
    /// own name is no secret, even when a short key ("ollama") is part of it.
    var assistantsText: String { LinkJSON.array(entries.map(\.json)).encoded() }
}
