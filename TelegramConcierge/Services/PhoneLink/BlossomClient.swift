import BrigliaLink
import Foundation
import NIOCore
import NIOHTTP1

/// The Blossom calls of the phone channel (stage S10, plan §6.1): upload
/// (`PUT /upload`), download (`GET /<sha256>`) and delete
/// (`DELETE /<sha256>`), each authorized by a kind 24242 event signed with
/// a key made for that one upload. Nothing here keeps state; the caller
/// (`PhoneBlobs`) records what was uploaded where, with which key.
struct BlossomClient: Sendable {
    /// 50 MB per file (Telegram bot parity), plain bytes; the stored bytes
    /// carry the 16-byte tag on top.
    static let maximumFileBytes = 50 * 1_000_000
    static var maximumStoredBytes: Int { maximumFileBytes + BlobCipher.tagBytes }
    /// The relay fallback: stored bytes up to 256 KB travel inline.
    static let maximumInlineBytes = 256 * 1_024

    struct Timing: Sendable {
        var uploadSeconds: Int64 = 300
        var downloadSeconds: Int64 = 300
        var deleteSeconds: Int64 = 30
    }

    /// How a host address or a file URL becomes an endpoint. Production:
    /// `BlobEndpoint(url:)` (https only, no private address).
    let endpoint: @Sendable (String) -> BlobEndpoint?
    let group: EventLoopGroup
    var timing = Timing()
    var permission: PhonePermission?

    enum UploadFailure: Error, Equatable, Sendable {
        case address
        /// The host answered, and not with a matching descriptor.
        case refused(status: Int)
        case unreachable
    }

    /// Uploads `stored` (whose SHA-256 is `sha256Hex`) to the host at
    /// `base`. Success means the host answered 2xx with a descriptor naming
    /// the same hash and size; the URL returned is built here
    /// (`<base>/<sha256>`), never taken from the host's answer.
    func upload(_ stored: [UInt8], sha256Hex: String, to base: String, secret: LinkSecretKey, now: Int64) async -> Result<String, UploadFailure> {
        guard let host = endpoint(base) else { return .failure(.address) }
        var entropy = SystemEntropy()
        guard let authorization = try? BlossomAuth.header(.upload, sha256Hex: sha256Hex, now: now, secret: secret, entropy: &entropy) else {
            return .failure(.address)
        }
        let response: BlobHTTP.Response
        do {
            response = try await BlobHTTP.exchange(
                .PUT, host.with(path: "/upload"),
                headers: [("Authorization", authorization), ("Content-Type", "application/octet-stream"), ("X-SHA-256", sha256Hex)],
                body: stored, maximumBody: 16_384, timeoutSeconds: timing.uploadSeconds, group: group, permission: permission)
        } catch let failure as BlobHTTP.Failure {
            switch failure {
            case .refused, .forbiddenResolution: return .failure(.address)
            default: return .failure(.unreachable)
            }
        } catch {
            return .failure(.unreachable)
        }
        guard (200...299).contains(response.status) else { return .failure(.refused(status: response.status)) }
        guard let descriptor = try? JSONSerialization.jsonObject(with: Data(response.body)) as? [String: Any],
              let sha = descriptor["sha256"] as? String, LinkText.same(sha, sha256Hex) else {
            return .failure(.refused(status: response.status))
        }
        if let size = (descriptor["size"] as? NSNumber)?.intValue, size != stored.count { return .failure(.refused(status: response.status)) }
        return .success(host.base + "/" + sha256Hex)
    }

    enum Download: Equatable, Sendable {
        case bytes([UInt8])
        /// The host says the blob is not there (404, 410).
        case gone
        /// Not a URL the computer will fetch (plan §6, the coordinator's
        /// rule for phone-supplied URLs).
        case refusedAddress
        /// Larger than the cap, by its header or by what arrived.
        case tooLarge
        /// Anything else: tried again later.
        case unavailable
    }

    func download(_ url: String, maximumBytes: Int) async -> Download {
        guard let target = endpoint(url) else { return .refusedAddress }
        do {
            let response = try await BlobHTTP.exchange(
                .GET, target, maximumBody: maximumBytes, timeoutSeconds: timing.downloadSeconds, group: group, permission: permission)
            switch response.status {
            case 200: return .bytes(response.body)
            case 404, 410: return .gone
            default: return .unavailable
            }
        } catch let failure as BlobHTTP.Failure {
            switch failure {
            case .tooLarge: return .tooLarge
            case .refused, .forbiddenResolution: return .refusedAddress
            default: return .unavailable
            }
        } catch {
            return .unavailable
        }
    }

    /// True when the host no longer holds the blob (2xx, or 404/410).
    func delete(sha256Hex: String, at base: String, secret: LinkSecretKey, now: Int64) async -> Bool {
        guard let host = endpoint(base) else { return false }
        var entropy = SystemEntropy()
        guard let authorization = try? BlossomAuth.header(.delete, sha256Hex: sha256Hex, now: now, secret: secret, entropy: &entropy),
              let response = try? await BlobHTTP.exchange(
                .DELETE, host.with(path: "/" + sha256Hex), headers: [("Authorization", authorization)],
                maximumBody: 16_384, timeoutSeconds: timing.deleteSeconds, group: group) else { return false }
        return (200...299).contains(response.status) || response.status == 404 || response.status == 410
    }

    /// The default file hosts (plan §1.3): those that accepted encrypted
    /// uploads from a fresh key on 2026-12-29. Data, not a promise. A fourth
    /// one takes only pictures, sound and video by now.
    static let defaultHosts = [
        "https://nostr.download",
        "https://blossom.data.haus",
        "https://blossom.ditto.pub",
    ]
}
