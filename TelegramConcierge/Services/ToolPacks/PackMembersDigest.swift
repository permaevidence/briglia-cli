import Foundation

// MARK: - Members pinned by a digest (private toolchain plan §32.3)
//
// The Linux LibreOffice payload has ≈ 15,000 members; compiling the list
// would be decoded at every launcher start. Its pin carries the SHA-256 of
// the canonical JSON of the sorted list instead. `scripts/toolchain_pins.py`
// (`members_digest`) computes the same value from the archive.

extension PackPayload {
    /// SHA-256 of `{"format":1,"members":[…]}` in `PackCanonicalJSON`'s
    /// spelling, the members sorted by the UTF-8 bytes of their paths, each
    /// `{path, type, size?, sha256?, linkTarget?}` with absent fields omitted.
    static func membersDigest(_ members: [PackMember]) -> String {
        let rows: [PackJSONValue] = members.sorted { Array($0.path.utf8).lexicographicallyPrecedes(Array($1.path.utf8)) }.map { m in
            var o: [String: PackJSONValue] = ["path": .string(m.path), "type": .string(m.type.rawValue)]
            if let s = m.size { o["size"] = .int(s) }
            if let h = m.sha256 { o["sha256"] = .string(h) }
            if let t = m.linkTarget { o["linkTarget"] = .string(t) }
            return .object(o)
        }
        return PackCanonicalJSON.sha256Hex(.object(["format": .int(1), "members": .array(rows)]))
    }

    /// nil when `actual` has exactly the pinned digest (and count).
    static func compareDigest(_ actual: [PackMember], digest: String, count: Int?) -> String? {
        if let count, actual.count != count { return "\(actual.count) members, pinned \(count)" }
        return membersDigest(actual) == digest.lowercased() ? nil : "the member list does not match its pinned digest"
    }
}
