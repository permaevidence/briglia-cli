import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The files the assistant sent to the app chat, and where they are
/// (phone channel stage S10, plan §6.1, §4.4, §5.5). Owned by the phone
/// link (`PhoneLinkService`), on the main actor.
///
/// For each file: its stored (encrypted) bytes in `phone-outbox-files/`,
/// and a record in `phone-blobs.json` of the entry it was posted as and of
/// every upload (host, the key made for it, when). The record is written
/// **before** an upload is tried, so a crash at any point leaves enough to
/// delete what reached a host.
///
/// - **Deleted after acknowledgement.** When the outgoing log no longer
///   holds the entry (every phone it was for acknowledged it or was
///   unpaired, or the 30-day rule dropped it), each upload is deleted with
///   its own key, then the local bytes and the record. A record whose
///   entry was never written (a crash between the upload and the post) is
///   the same case.
/// - **The 72-hour sweep.** An upload older than 72 hours is deleted from
///   its host even while a phone still owes the entry; the local bytes
///   stay while the entry is owed, so the file can be uploaded again to
///   the same hosts (the URL is the hash: the description stays right), at
///   most once a day, while a phone that still owes it is present.
/// - **Not known is not empty.** A record file that cannot be read stops
///   new sends and every deletion until it can; it is never overwritten.
@MainActor
final class PhoneBlobs {
    nonisolated static let recordsFileName = "phone-blobs.json"
    nonisolated static let filesDirectoryName = "phone-outbox-files"
    nonisolated static let hostsFileName = "phone-blob-hosts.json"
    nonisolated static let sweepSeconds: Int64 = 72 * 3_600
    nonisolated static let reuploadSpacingSeconds: Int64 = 24 * 3_600
    /// Uploads per file.
    nonisolated static let copies = 2

    struct Upload: Codable, Equatable {
        var host: String
        /// The per-upload key (hex): it signed the upload, it signs the delete.
        var key: String
        var at: Int64
        /// Accepted by the host (the URL is in the description).
        var accepted: Bool
        /// The host no longer holds it (deleted, or it said so).
        var gone: Bool
    }

    struct Record: Codable, Equatable {
        var sha: String
        /// The id of the outgoing entry the file was posted as.
        var mid: String
        var at: Int64
        var size: Int
        var inline: Bool
        var uploads: [Upload]
        var reuploadedAt: Int64?
    }

    private struct Document: Codable {
        var v = 1
        var files: [Record] = []
    }

    enum Loaded: Equatable {
        case known([Record])
        case unreadable
    }

    let directory: URL
    private var records: Loaded = .known([])
    /// Files being sent by this process right now: not touched by the tick.
    private var sending: Set<String> = []
    private var deleting = false
    private(set) var deletes = 0
    private(set) var failedDeletes = 0
    /// (Stage S11) Failed DELETEs back off, per upload and host: they are
    /// tried again 1 minute, 5 minutes, 30 minutes, 2 hours and 12 hours
    /// after the 1st to 5th failure, then every 12 hours; once past the
    /// upload's expiry horizon (`deleteHorizon`, when a record no phone
    /// owes is let go) one DELETE goes out whatever the backoff says, then
    /// the spacing goes on. Memory only: after a restart at most one DELETE
    /// per upload and host goes out at once, then the backoff starts again.
    /// Which uploads are deleted, and from when, is not changed by it.
    struct DeleteRetry: Equatable {
        var failures: Int
        var next: Int64
        var finalTried: Bool
    }
    nonisolated static let deleteBackoffSeconds: [Int64] = [60, 300, 1_800, 7_200, 43_200]
    /// After how long an upload's record no phone owes is let go even if
    /// its host never deleted it (the age past which the tick drops it).
    nonisolated static let deleteHorizonSeconds: Int64 = sweepSeconds * 2
    private(set) var deleteRetries: [String: DeleteRetry] = [:]
    private(set) var reuploads = 0
    /// Each host's last upload outcome in this run (doctor).
    private(set) var lastUpload: [String: (ok: Bool, at: Int64)] = [:]

    init(directory: URL, confirmedEmpty: Bool = false) {
        self.directory = directory
        if !confirmedEmpty { records = load() }
    }

    var filesDirectory: URL { directory.appendingPathComponent(Self.filesDirectoryName) }
    private var recordsURL: URL { directory.appendingPathComponent(Self.recordsFileName) }

    var known: [Record]? {
        if case .known(let list) = records { return list }
        return nil
    }

    func reload() { records = load() }

    private func load() -> Loaded {
        var information = stat()
        if lstat(recordsURL.path, &information) != 0 { return errno == ENOENT ? .known([]) : .unreadable }
        guard let data = try? Data(contentsOf: recordsURL), let document = try? JSONDecoder().decode(Document.self, from: data),
              document.v == 1 else { return .unreadable }
        return .known(document.files)
    }

    /// (Selftests only.) A save of a list for which this returns true fails
    /// before anything is written, as a failed atomic write does: the file
    /// keeps what it held.
    nonisolated(unsafe) static var saveFaultForTesting: (([Record]) -> Bool)?

    private func save(_ list: [Record]) -> Bool {
        if let fail = Self.saveFaultForTesting, fail(list) {
            records = load()
            return false
        }
        guard let data = try? JSONEncoder().encode(Document(files: list)),
              (try? PrivateStorage.writeAtomically(data, to: recordsURL, mode: 0o600)) != nil else {
            // What the file holds now is not known: read it again.
            records = load()
            return false
        }
        records = .known(list)
        return true
    }

    private func update(_ sha: String, _ change: (inout Record) -> Void) -> Bool {
        guard case .known(var list) = records, let index = list.firstIndex(where: { $0.sha == sha }) else { return false }
        change(&list[index])
        return save(list)
    }

    // MARK: Hosts

    /// The user's own hosts (`briglia phone blobs add`), first, then the
    /// default list. Nil when the user's list cannot be read.
    nonisolated static func hosts(in directory: URL, defaults: [String]) -> [String]? {
        guard let own = ownHosts(in: directory) else { return nil }
        var out: [String] = []
        for host in own + defaults where !out.contains(host) { out.append(host) }
        return out
    }

    nonisolated static func ownHosts(in directory: URL) -> [String]? {
        let url = directory.appendingPathComponent(hostsFileName)
        var information = stat()
        if lstat(url.path, &information) != 0 { return errno == ENOENT ? [] : nil }
        guard let data = try? Data(contentsOf: url), let list = try? JSONDecoder().decode([String].self, from: data) else { return nil }
        return list
    }

    nonisolated static func saveOwnHosts(_ list: [String], in directory: URL) throws {
        try PrivateStorage.writeAtomically(try JSONEncoder().encode(list), to: directory.appendingPathComponent(hostsFileName), mode: 0o600)
    }

    // MARK: Sending

    enum Sent: Equatable {
        /// Uploaded: the URLs, first is the primary.
        case uploaded([String])
        /// No host took it and it is small enough for the relays.
        case inline
    }

    enum SendFailure: Error, Equatable {
        /// No host took it and it is too large for the relays.
        case noHost
        /// The record file cannot be read or written.
        case storage
    }

    /// Stores a sealed file and uploads it to `copies` hosts of `hosts`, in
    /// order. The record exists before the first upload is tried.
    func send(_ sealed: BlobCipher.Sealed, mid: String, hosts: [String], client: BlossomClient, now: @MainActor () -> Int64) async -> Result<Sent, SendFailure> {
        // (The 50 MB cap is the caller's, before anything is encrypted.)
        guard case .known(var list) = records else { return .failure(.storage) }
        let sha = sealed.storedSHA256
        sending.insert(sha)
        defer { sending.remove(sha) }
        // The same sealed bytes again: only if a caller reused a sealing
        // (every caller here seals afresh, with a new key, so it does not
        // happen). One record per hash, naming only the later entry: the
        // deletion then waits for that entry alone, not for both (Codex S10
        // round 1, note 6).
        if list.contains(where: { $0.sha == sha }) {
            guard update(sha, { $0.mid = mid; $0.at = now() }) else { return .failure(.storage) }
        } else {
            do {
                try PrivateStorage.ensureDirectory(filesDirectory)
                try PrivateStorage.writeAtomically(Data(sealed.stored), to: filesDirectory.appendingPathComponent(sha), mode: 0o600)
            } catch {
                return .failure(.storage)
            }
            list.append(Record(sha: sha, mid: mid, at: now(), size: sealed.stored.count, inline: false, uploads: [], reuploadedAt: nil))
            guard save(list) else { return .failure(.storage) }
        }
        var urls: [String] = []
        for host in hosts where urls.count < Self.copies {
            if known?.first(where: { $0.sha == sha })?.uploads.contains(where: { $0.host == host && $0.accepted && !$0.gone }) == true {
                urls.append(host + "/" + sha)
                continue
            }
            var entropy = SystemEntropy()
            let key = LinkSecretKey.generate(entropy: &entropy)
            // The key is written down before the host can hold anything.
            guard update(sha, { $0.uploads.append(Upload(host: host, key: LinkHex.encode(key.secretBytes()), at: now(), accepted: false, gone: false)) }) else {
                return .failure(.storage)
            }
            let result = await client.upload(sealed.stored, sha256Hex: sha, to: host, secret: key, now: now() / 1_000)
            switch result {
            case .success(let url):
                lastUpload[host] = (true, now())
                _ = update(sha) { record in
                    if let index = record.uploads.lastIndex(where: { $0.host == host }) { record.uploads[index].accepted = true }
                }
                // (Codex S10 round 1, R4.) A URL is given out only once the
                // file says this host has it: the accepted flag is what an
                // upload again after the sweep goes by. Read back, whatever
                // the save reported; anything else is a storage failure,
                // and the uploads tried so far stay recorded for the tick.
                guard acceptedOnDisk(sha, host: host, key: LinkHex.encode(key.secretBytes())) else { return .failure(.storage) }
                urls.append(url)
            case .failure:
                lastUpload[host] = (false, now())
            }
        }
        if !urls.isEmpty { return .success(.uploaded(urls)) }
        guard sealed.stored.count <= BlossomClient.maximumInlineBytes else { return .failure(.noHost) }
        _ = update(sha) { $0.inline = true }
        return .success(.inline)
    }

    /// Whether the record file, read now, holds this upload as accepted.
    private func acceptedOnDisk(_ sha: String, host: String, key: String) -> Bool {
        guard case .known(let list) = load(), let record = list.first(where: { $0.sha == sha }) else { return false }
        return record.uploads.contains { $0.host == host && $0.key == key && $0.accepted }
    }

    /// A send that ended without its entry being written: the record is
    /// left for the tick, which deletes what reached a host.
    func abandon(_ sha: String) { sending.remove(sha) }

    // MARK: Upkeep

    private func retryKey(_ sha: String, _ upload: Upload) -> String { sha + "/" + upload.host + "/" + upload.key }

    private func pastHorizon(_ upload: Upload, _ nowMS: Int64) -> Bool { nowMS - upload.at > Self.deleteHorizonSeconds * 1_000 }

    /// Whether a DELETE of this upload goes out now: none failed yet, its
    /// retry time came, or it is past its horizon and the one DELETE that
    /// ignores the backoff has not gone out.
    private func deleteDue(_ sha: String, _ upload: Upload, _ nowMS: Int64) -> Bool {
        guard let retry = deleteRetries[retryKey(sha, upload)] else { return true }
        if nowMS >= retry.next { return true }
        return pastHorizon(upload, nowMS) && !retry.finalTried
    }

    private func noteDelete(_ sha: String, _ upload: Upload, ok: Bool, _ nowMS: Int64) {
        let key = retryKey(sha, upload)
        guard !ok else { deleteRetries[key] = nil; return }
        var retry = deleteRetries[key] ?? DeleteRetry(failures: 0, next: 0, finalTried: false)
        if pastHorizon(upload, nowMS) { retry.finalTried = true }
        retry.failures += 1
        retry.next = nowMS + Self.deleteBackoffSeconds[min(retry.failures, Self.deleteBackoffSeconds.count) - 1] * 1_000
        deleteRetries[key] = retry
    }

    private func forgetRetries(_ sha: String) {
        deleteRetries = deleteRetries.filter { !$0.key.hasPrefix(sha + "/") }
    }

    /// Deletes what is no longer owed, sweeps old uploads, uploads again a
    /// file a present phone still owes. `owes`: whether the outgoing log
    /// holds an entry (nil: not known, nothing is done for that file).
    /// `presentOwer`: whether a phone that still owes that entry is present
    /// now (Codex S10 round 1, note 7: not merely any phone).
    func tick(owes: (String) -> Bool?, presentOwer: (String) -> Bool, client: BlossomClient,
              permission: (String) -> PhonePermission? = { _ in nil }, now: @MainActor () -> Int64) async {
        guard !deleting, case .known(let list) = records else { return }
        deleting = true
        defer { deleting = false }
        for record in list where !sending.contains(record.sha) {
            guard let owed = owes(record.mid) else { continue }
            let nowMS = now()
            if !owed {
                // Every upload is deleted, then the bytes and the record.
                var all = true
                for upload in record.uploads where !upload.gone {
                    guard let key = try? LinkSecretKey(hex: upload.key) else { continue }
                    // (Stage S11) A host that failed waits for its retry time.
                    guard deleteDue(record.sha, upload, nowMS) else { all = false; continue }
                    let ok = await client.delete(sha256Hex: record.sha, at: upload.host, secret: key, now: nowMS / 1_000)
                    // (Codex S11 round 1 note) The retry time counts from when the outcome came back.
                    noteDelete(record.sha, upload, ok: ok, now())
                    if ok {
                        deletes += 1
                        _ = update(record.sha) { item in
                            if let index = item.uploads.firstIndex(where: { $0.host == upload.host && $0.key == upload.key }) { item.uploads[index].gone = true }
                        }
                    } else {
                        failedDeletes += 1
                        all = false
                    }
                }
                // A host that has not deleted after the sweep time is not
                // asked forever: the record goes once the uploads are old.
                let stale = record.uploads.allSatisfy { $0.gone || nowMS - $0.at > Self.sweepSeconds * 1_000 * 2 }
                guard all || stale else { continue }
                if unlink(filesDirectory.appendingPathComponent(record.sha).path) != 0, errno != ENOENT { continue }
                guard case .known(var current) = records else { return }
                current.removeAll { $0.sha == record.sha }
                if save(current) { forgetRetries(record.sha) }
                continue
            }
            // Still owed: the sweep, then perhaps an upload again.
            for upload in record.uploads where !upload.gone && nowMS - upload.at > Self.sweepSeconds * 1_000 {
                guard let key = try? LinkSecretKey(hex: upload.key) else { continue }
                guard deleteDue(record.sha, upload, nowMS) else { continue }
                let ok = await client.delete(sha256Hex: record.sha, at: upload.host, secret: key, now: nowMS / 1_000)
                noteDelete(record.sha, upload, ok: ok, now())
                if ok {
                    deletes += 1
                    _ = update(record.sha) { item in
                        if let index = item.uploads.firstIndex(where: { $0.host == upload.host && $0.key == upload.key }) { item.uploads[index].gone = true }
                    }
                } else {
                    failedDeletes += 1
                }
            }
            guard presentOwer(record.mid), !record.inline, let current = known?.first(where: { $0.sha == record.sha }),
                  current.uploads.contains(where: { $0.accepted }),
                  current.uploads.filter({ $0.accepted }).allSatisfy({ $0.gone }),
                  nowMS - (current.reuploadedAt ?? 0) > Self.reuploadSpacingSeconds * 1_000,
                  let bytes = try? Data(contentsOf: filesDirectory.appendingPathComponent(record.sha)) else { continue }
            _ = update(record.sha) { $0.reuploadedAt = nowMS }
            // The same hosts: the description names their URLs.
            for host in Set(current.uploads.filter { $0.accepted }.map { $0.host }).sorted() {
                guard presentOwer(record.mid) else { break }
                var uploader = client
                uploader.permission = permission(record.mid)
                var entropy = SystemEntropy()
                let key = LinkSecretKey.generate(entropy: &entropy)
                guard update(record.sha, { $0.uploads.append(Upload(host: host, key: LinkHex.encode(key.secretBytes()), at: nowMS, accepted: false, gone: false)) }) else { break }
                if case .success = await uploader.upload([UInt8](bytes), sha256Hex: record.sha, to: host, secret: key, now: nowMS / 1_000) {
                    reuploads += 1
                    _ = update(record.sha) { item in
                        if let index = item.uploads.lastIndex(where: { $0.host == host }) { item.uploads[index].accepted = true }
                    }
                }
            }
        }
    }

    /// `/deleteuserdata` and "reset phone link": the records and the bytes
    /// go. (What the hosts hold is swept by nobody after that; it is
    /// ciphertext whose key was only in the gift-wrapped rumors.)
    func wipe() -> Bool {
        let removedFiles = (try? FileManager.default.removeItem(at: filesDirectory)) != nil || !FileManager.default.fileExists(atPath: filesDirectory.path)
        if unlink(recordsURL.path) != 0, errno != ENOENT { records = load(); return false }
        records = .known([])
        deleteRetries = [:]
        return removedFiles
    }
}

/// A file a phone sent, as the phone link hands it to the assistant
/// (stage S10): fetched, its hash checked, decrypted.
struct PhoneInboundFile: Sendable {
    /// The carrier's id (the same on every resend).
    let carrierID: String
    /// The item's id and the phone (hex): what a text's `of` names.
    let itemID: String
    let device: String
    let bytes: [UInt8]
    let mimeType: String
    /// The `name` tag, as sent (the assistant makes a safe name of it).
    let name: String?
    let fileClass: LinkEnvelope.FileClass?
    /// The `of` tag: the text this file belongs to.
    let attachedTo: String?
}

/// What the assistant made of a phone's file: the carrier's outcome, and a
/// notice for that phone when it must be told something (a voice note
/// that could not be transcribed).
struct PhoneFileOutcome: Sendable, Equatable {
    let outcome: CarrierOutcome
    let notice: String?
    /// Whether this call was the file's first acceptance (a turn started,
    /// queued or held, or the file newly waiting for its text): false for
    /// a resend of a file the assistant already holds, and for a file that
    /// was not taken. A first acceptance is what is copied to the
    /// assistant's other phones (plan §5.2), once.
    var first: Bool = false
}
