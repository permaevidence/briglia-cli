import Foundation

/// One request owns its deadline, engine decision and result budget, including
/// the walk and all descriptor inputs of a filtered search.
final class DiscoverySearch {
    typealias Mode = DiscoveryTools.GrepOutputMode
    typealias Result = DiscoveryTools.OpResult
    enum Failure: Error {
        case invalid(String)
        case unavailable(String)
        case partial(String)
        case timedOut
        case cancelled
    }

    let root: String
    let resolved: String
    let direct: Bool
    let pattern: String
    let mode: Mode? // nil for glob
    let filter: DiscoveryFilter?
    let type: String?
    let insensitive: Bool
    let multiline: Bool
    let before: Int
    let after: Int
    let limit: Int
    let register: ((Process) -> Void)?
    let unregister: ((Process) -> Void)?
    let deadline: TimeInterval
    let testing = DiscoveryTools.testing
    let buffers = DiscoveryBuffers()
    lazy var redactor = testing?.redactor ?? BashTools.SecretRedactor()
    lazy var previews = DiscoveryPreview(redactor: redactor)
    var results = DiscoveryResults()
    var inputDate: Date?
    var engine = "ripgrep"
    var fallback: String?
    var reason: String?
    var startedSearch = false

    var context: Bool { before > 0 || after > 0 }
    var shallow: Bool { mode == nil && filter?.recursive == false }

    static func run(root: String, direct: Bool, pattern: String, mode: Mode?, include: String?,
                    type: String? = nil, insensitive: Bool = false, multiline: Bool = false,
                    before: Int = 0, after: Int = 0, limit: Int,
                    register: ((Process) -> Void)?, unregister: ((Process) -> Void)?) async -> Result {
        do {
            let search = try DiscoverySearch(root: root, direct: direct, pattern: pattern, mode: mode,
                                             include: include, type: type, insensitive: insensitive,
                                             multiline: multiline, before: before, after: after,
                                             limit: limit, register: register, unregister: unregister)
            do {
                try search.checkTime()
                try await search.selectEngine()
                try search.checkTime()
            } catch Failure.timedOut {
                // A skipped record can precede a stall. Report why the search stopped.
                search.reason = "Search timed out. Narrow the path or pattern."
            } catch Failure.partial(let why) {
                search.incomplete(why)
            }
            if Task.isCancelled { throw Failure.cancelled }
            if let reason = search.reason, search.results.total == 0 { throw Failure.invalid(reason) }
            return try search.response()
        } catch Failure.cancelled {
            return Self.error("Search cancelled")
        } catch Failure.invalid(let message) {
            return Self.error(message)
        } catch {
            return Self.error("Search failed. Narrow the path or pattern and try again.")
        }
    }

    static func error(_ message: String) -> Result {
        let redactor = DiscoveryTools.testing?.redactor ?? BashTools.SecretRedactor()
        let safe = MarkerNeutralizer.escape(redactor.redact(message))
        guard let data = try? JSONSerialization.data(withJSONObject: ["error": safe]),
              data.count <= TruncationService.maxBytes else {
            return Result(content: #"{"error":"Search failed. Shorten the path or pattern."}"#)
        }
        return Result(content: String(decoding: data, as: UTF8.self))
    }

    private init(root: String, direct: Bool, pattern: String, mode: Mode?, include: String?,
                 type: String?, insensitive: Bool, multiline: Bool, before: Int, after: Int, limit: Int,
                 register: ((Process) -> Void)?, unregister: ((Process) -> Void)?) throws {
        deadline = ProcessInfo.processInfo.systemUptime + (DiscoveryTools.testing?.timeout ?? 30)
        guard ![root, pattern, include ?? "", type ?? ""].contains(where: { $0.utf8.contains(0) }),
              let resolved = PackStore.realPath(root) else { throw Failure.invalid("Invalid search path or filter") }
        guard !direct || RuntimeFS.kind(resolved) == .regular else {
            throw Failure.invalid("Cannot grep a non-regular file")
        }
        guard pattern.utf8.count <= 64 * 1024, (type?.utf8.count ?? 0) <= 1024 else {
            throw Failure.invalid("Search pattern or type too long")
        }
        self.root = root
        self.resolved = resolved
        self.direct = direct
        self.pattern = pattern
        self.mode = mode
        filter = try include.map { try DiscoveryFilter($0, grep: mode != nil) }
        self.type = type == "" ? nil : type
        self.insensitive = insensitive
        self.multiline = multiline
        guard before <= DiscoveryTools.parseBound, after <= DiscoveryTools.parseBound else {
            throw Failure.invalid("Context exceeds the search limit. Request fewer lines.")
        }
        self.before = mode == .content ? max(0, before) : 0
        self.after = mode == .content ? max(0, after) : 0
        self.limit = min(max(1, limit), DiscoveryTools.maxResultsHardCap)
        self.register = register
        self.unregister = unregister
    }

    func checkTime() throws {
        if Task.isCancelled { throw Failure.cancelled }
        if ProcessInfo.processInfo.systemUptime >= deadline {
            throw Failure.timedOut
        }
    }

    func incomplete(_ why: String) {
        if reason == nil { reason = why }
    }

    /// Compare filesystem bytes. Canonically equivalent names can coexist on Linux.
    func relativePath(_ path: String) -> String? {
        guard path.utf8.count <= DiscoveryBuffers.path, !path.utf8.contains(0) else { return nil }
        for base in [resolved, root] {
            let prefix = base.hasSuffix("/") ? base : base + "/"
            if path.utf8.starts(with: prefix.utf8) {
                let relative = String(decoding: path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
                guard !relative.isEmpty, !relative.split(separator: "/").contains("..") else { return nil }
                return relative
            }
        }
        return nil
    }

    func displayPath(_ path: String) throws -> String? {
        if direct { return path.utf8.elementsEqual(resolved.utf8) ? root : nil }
        guard let relative = relativePath(path) else { return nil }
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard let last = parts.last, !last.isEmpty, !parts.contains(where: { $0.isEmpty || $0.hasPrefix(".") }),
              !parts.dropLast().contains(where: { DiscoveryTools.bakedInIgnores.contains(String($0)) }),
              !shallow || parts.count == 1,
              try filter?.matches(relative, name: String(last), search: self) != false else { return nil }
        return (root.hasSuffix("/") ? root : root + "/") + relative
    }
}

/// A narrowing filter shared by both walkers. No positive command-line
/// overrides, which would take precedence over project ignore rules.
struct DiscoveryFilter {
    let source: String
    let recursive: Bool
    private let basename: Bool
    private let regex: NSRegularExpression

    init(_ pattern: String, grep: Bool) throws {
        let invalid = DiscoverySearch.Failure.invalid("Invalid glob or include pattern")
        guard pattern.utf8.count <= 4096 else { throw invalid }
        var body = pattern[...]
        while body.hasPrefix("./") { body = body.dropFirst(2) }
        guard !body.isEmpty, !body.hasPrefix("/"), !body.hasSuffix("/"),
              !body.split(separator: "/").contains("..") else { throw invalid }
        source = String(body)
        recursive = body.contains("/") || body.contains("**")
        basename = grep && !body.contains("/")
        var out = "\\A"
        var braces = 0
        while let c = body.popFirst() {
            switch c {
            case "*":
                if body.first == "*" {
                    body.removeFirst()
                    if body.first == "/" {
                        body.removeFirst()
                        out += "(?:.*/)?"
                    } else { out += ".*" }
                } else { out += "[^/]*" }
            case "?": out += "[^/]"
            case "{":
                braces += 1
                guard braces <= 32 else { throw invalid }
                out += "(?:"
            case "," where braces > 0: out += "|"
            case "}":
                guard braces > 0 else { throw invalid }
                braces -= 1
                out += ")"
            case "[":
                guard let end = body.firstIndex(of: "]") else { throw invalid }
                var chars = body[..<end]
                let inverted = chars.first == "!" || chars.first == "^"
                if inverted { chars.removeFirst() }
                guard !chars.isEmpty, !chars.contains("["), !chars.contains("/"), !chars.contains("\\") else { throw invalid }
                out += "(?!/)[" + (inverted ? "^" : "") + String(chars) + "]"
                body = body[body.index(after: end)...]
            case "\\":
                guard let literal = body.popFirst() else { throw invalid }
                out += NSRegularExpression.escapedPattern(for: String(literal))
            default: out += NSRegularExpression.escapedPattern(for: String(c))
            }
        }
        guard braces == 0,
              let regex = try? NSRegularExpression(pattern: out + "\\z", options: .dotMatchesLineSeparators) else {
            throw invalid
        }
        self.regex = regex
    }

    func matches(_ relative: String, name: String, search: DiscoverySearch) throws -> Bool {
        let value = basename ? name : relative
        var matched = false
        var failed = false
        regex.enumerateMatches(in: value, options: .reportProgress,
                               range: NSRange(location: 0, length: value.utf16.count)) { result, flags, stop in
            if flags.contains(.progress) { search.testing?.matching(.glob) }
            failed = flags.contains(.internalError)
            matched = result != nil
            if failed || matched || Task.isCancelled || ProcessInfo.processInfo.systemUptime >= search.deadline {
                stop.pointee = true
            }
        }
        try search.checkTime()
        if failed { throw DiscoverySearch.Failure.partial("Glob matching failed. Simplify the pattern.") }
        return matched
    }
}
