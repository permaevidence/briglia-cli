import Foundation
#if os(macOS)

// MARK: - DNS case (§27.3 item 3)
//
// WebKit's lookups go through mDNSResponder, which logs each query with a
// hashed name tag (`name hash: <dn:XXXXXX>`). After the runs, the same names
// are looked up once more with `dscacheutil` to learn their tags; the
// control window must contain them, the production window must not.

extension WebKitMatrix {
    struct LogLine: Equatable { var at: Date; var tag: String; var fromCalibration: Bool }

    /// The hashed name token: `name hash: <dn:…>` on query-record lines,
    /// `hostname: <private> <dn:…>` on WebKit's getaddrinfo lines.
    static let tagPattern = try! NSRegularExpression(pattern: #"<(dn:[A-Za-z0-9+/=]+)>"#)

    /// `log show --style compact` lines of mDNSResponder → (time, tag, is the
    /// calibration lookup).
    static func parseLog(_ text: String) -> [LogLine] {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var out: [LogLine] = []
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            guard line.count > 23, let at = f.date(from: String(line.prefix(23))) else { continue }
            let range = NSRange(line.startIndex..., in: line)
            guard let m = tagPattern.firstMatch(in: line, range: range), let r = Range(m.range(at: 1), in: line) else { continue }
            out.append(LogLine(at: at, tag: String(line[r]), fromCalibration: line.contains("(dscacheutil)")))
        }
        return out
    }

    /// Tags seen (outside calibration lookups) within [from, to).
    static func tags(_ lines: [LogLine], from: Date, to: Date) -> Set<String> {
        Set(lines.filter { !$0.fromCalibration && $0.at >= from && $0.at < to }.map(\.tag))
    }

    /// The tag of the calibration lookup made within [from, to).
    static func calibrationTag(_ lines: [LogLine], from: Date, to: Date) -> String? {
        lines.first { $0.fromCalibration && $0.at >= from && $0.at < to }?.tag
    }

    static func dnsCases(root: URL, helper: String) -> [WebKitMatrixCase] {
        func fail(_ why: String) -> [WebKitMatrixCase] {
            [WebKitMatrixCase(id: "dns-name", destination: "dns", covered: false, reason: why),
             WebKitMatrixCase(id: "dns-prefetch", destination: "dns", covered: false, reason: why)]
        }
        let id = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
        let nameHost = "bm\(id)a.example.com", hintHost = "bm\(id)b.example.com"
        let page = root.appendingPathComponent("dns-\(id).html")
        let html = #"<html><head><link rel="dns-prefetch" href="http://\#(hintHost)/"></head><body><img src="http://\#(nameHost)/n.png"></body></html>"#
        guard (try? PrivateStorage.writeAtomically(Data(html.utf8), to: page, mode: 0o600)) != nil else { return fail("cannot write the page") }
        let t0 = Date()
        Thread.sleep(forTimeInterval: 1.1)
        let c = helperRun(helper, page: page, root: root, variant: "control")
        Thread.sleep(forTimeInterval: 1.1)
        let t1 = Date()
        Thread.sleep(forTimeInterval: 1.1)
        let p = helperRun(helper, page: page, root: root, variant: "production")
        Thread.sleep(forTimeInterval: 1.1)
        let t2 = Date()
        Thread.sleep(forTimeInterval: 1.1)
        lookup(nameHost)
        Thread.sleep(forTimeInterval: 1.1)
        let t3 = Date()
        Thread.sleep(forTimeInterval: 1.1)
        lookup(hintHost)
        Thread.sleep(forTimeInterval: 1.1)
        let t4 = Date()
        guard c.ok, p.ok else { return fail("a helper run did not complete") }
        guard let text = logShow(from: t0.addingTimeInterval(-1), to: t4.addingTimeInterval(2)) else { return fail("mDNSResponder log unreadable (inconclusive)") }
        let lines = parseLog(text)
        guard let nameTag = calibrationTag(lines, from: t2, to: t3), let hintTag = calibrationTag(lines, from: t3, to: t4.addingTimeInterval(2)) else {
            return fail("calibration lookups not seen in the log (inconclusive)")
        }
        let control = tags(lines, from: t0, to: t1), production = tags(lines, from: t1, to: t2)
        func one(_ id: String, _ tag: String) -> WebKitMatrixCase {
            if !control.contains(tag) { return WebKitMatrixCase(id: id, destination: "dns", covered: false, reason: "control lookup not seen (inconclusive)") }
            let clean = !production.contains(tag)
            return WebKitMatrixCase(id: id, destination: "dns", covered: clean,
                                    reason: clean ? "control looked the name up; production did not" : "production looked the name up")
        }
        return [one("dns-name", nameTag), one("dns-prefetch", hintTag)]
    }

    static func lookup(_ host: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/dscacheutil")
        p.arguments = ["-q", "host", "-a", "name", host]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        if (try? p.run()) != nil { p.waitUntilExit() }
    }

    /// `/usr/bin/log` (never a shell builtin), compact style, mDNSResponder only.
    static func logShow(from: Date, to: Date) -> String? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        p.arguments = ["show", "--start", f.string(from: from), "--end", f.string(from: to),
                       "--predicate", #"process == "mDNSResponder""#, "--style", "compact"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }
}
#endif
