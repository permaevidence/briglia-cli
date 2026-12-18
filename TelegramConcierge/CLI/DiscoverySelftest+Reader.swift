import Foundation

extension DiscoveryFixtures {
    /// Real child + real pipes, including the production timeout and reap path.
    /// Inject failures after selection so even root CI sees deterministic EACCES.
    func child(for row: DiscoveryCase) throws -> String {
        let quote = PackLaunchers.shQuote
        let rg = quote(url("pinned-rg").path)
        var script = "#!/bin/sh\n"
        switch row.fault {
        case "denied", "walk":
            script += """
            \(rg) --glob='!denied' "$@"
            echo 'permission denied reading directory' >&2
            exit 2
            """
        case "malformed":
            script += """
            echo RAW_RECORD
            exec \(rg) --glob='!denied' "$@"
            """
        case "exit":
            script += "exit 2"
        case "stderr":
            try write("noise", Data(String(repeating: "RAW_STDERR \(secret)\n", count: 32_768).utf8))
            script += """
            echo 'read error' >&2
            /bin/cat \(quote(url("noise").path)) >&2
            \(rg) --glob='!denied' "$@"
            exit 2
            """
        case "cancel", "timeout":
            try write("noise", Data(repeating: 120, count: 256 * 1024))
            script += """
            /bin/cat \(quote(url("noise").path)) >&2
            /bin/cat \(quote(url("noise").path))
            exec /bin/sleep 15
            """
        case "split", "splitSecret", "record", "queue", "trim", "bound":
            for format in ["legacy", "json"] {
                try makeStream(row, json: format == "json", name: format)
            }
            script += """
            case " $* " in
              *" --json "*) input=\(quote(url("json").path)) ;;
              *) input=\(quote(url("legacy").path)) ;;
            esac
            /bin/cat "$input"

            """
            if row.fault == "split" || row.fault == "splitSecret" {
                script += "/bin/sleep 0.1\n/bin/cat \"$input.tail\"\n"
            }
            if row.fault == "trim" { script += "echo 'read error' >&2\nexit 2\n" }
        default:
            throw PackStoreError("unknown process fixture \(row.id)")
        }
        try write("child", Data((script + "\n").utf8), executable: true)
        return url("child").path
    }

    /// The byte budget applies to one record excluding its LF delimiter.
    /// Size the actual serialized record, including its variable absolute path.
    private func makeStream(_ row: DiscoveryCase, json: Bool, name: String) throws {
        let file = row.path(in: self) + (row.fault == "record" ? "/records" : "/list")
        try write(name, Data())
        let out = try FileHandle(forWritingTo: url(name))
        defer { try? out.close() }
        func record(_ number: Int, _ text: String) throws -> Data {
            if !json { return Data("\(file):\(number):\(text)".utf8) }
            let start = text.hasPrefix("HIT") ? 0 : text.utf8.count - 8
            let data: [String: Any] = [
                "path": ["text": file], "lines": ["text": text + "\n"],
                "line_number": number, "absolute_offset": 0,
                "submatches": [["match": ["text": "HIT"], "start": start, "end": start + 3]]
            ]
            return try JSONSerialization.data(withJSONObject: ["type": "match", "data": data],
                                              options: [.sortedKeys, .withoutEscapingSlashes])
        }
        func emit(_ bytes: Data) throws {
            try out.write(contentsOf: bytes)
            try out.write(contentsOf: Data([10]))
        }
        switch row.fault {
        case "record":
            guard let size = row.bytes else { throw PackStoreError("missing record size") }
            try emit(record(1, "HIT before"))
            let extra = size - (try record(2, "HIT huge")).count
            let middle = try record(2, "HIT huge" + String(repeating: "x", count: extra))
            guard middle.count == size else { throw PackStoreError("record size mismatch") }
            try emit(middle)
            try emit(record(3, "HIT after"))
        case "split", "splitSecret":
            let token = row.fault == "split" ? "🌿" : secret
            let bytes = try record(1, String(repeating: "x", count: 65_531) + token + "HIT tail")
            guard let range = bytes.range(of: Data(token.utf8)) else { throw PackStoreError("missing split point") }
            let split = range.lowerBound + token.utf8.count / 2
            try out.write(contentsOf: bytes.prefix(split))
            try write(name + ".tail", bytes.dropFirst(split) + Data([10]))
        case "queue", "trim", "bound":
            let n = row.fault == "queue" ? 160 : row.fault == "trim" ? 80 : 5001
            let text = row.fault == "queue" ? "HIT queue" + String(repeating: "x", count: 131_072)
                : row.fault == "trim" ? "HIT trim" + String(repeating: "x", count: 1800) : "HIT"
            for i in 1...n { try emit(record(i, text)) }
        default:
            throw PackStoreError("unknown stream")
        }
    }
}
