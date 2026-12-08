import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The one durable value that says whether Briglia should be running under
/// a host: `<data root>/host/intent.json`, guarded by `flock` on
/// `host/intent.lock`. It has two writers. The host writes `running` and
/// `stopped` by compare-and-write. A hosted Briglia writes `stopped` when it
/// accepts a stop (`HostQuit`), and only then.
///
/// `counter` only grows: every write is one generation more, also a write
/// that repeats the value already there. So a stop accepted here always
/// makes a new generation, also over an existing `stopped`, and whatever the
/// host had prepared against the old counter yields. A stop whose
/// generation could not be written is therefore never accepted, also when
/// the file already said `stopped`: an acceptance that leaves the counter
/// as it was can lose to a write prepared against that counter. Only the
/// same request id asking again writes nothing: that write already
/// happened.
enum HostIntent {
    struct Record: Codable, Equatable {
        var schema: Int = 1
        var desired: String
        var counter: Int
        var writer: String
        var requestID: String?
        var at: Int

        enum CodingKeys: String, CodingKey { case schema, desired, counter, writer, requestID = "request_id", at }
    }

    static let stopped = "stopped"
    static let running = "running"

    enum StopWrite: Equatable {
        /// A new generation was written and flushed.
        case written(counter: Int)
        /// The file already carries this request id with `stopped`.
        case alreadyDone(counter: Int)
        /// No new generation is known to be durable: the lock was not
        /// had, the file could not be read, or the write or its flush
        /// failed. Whatever the file says, this stop is not accepted.
        case failed
    }

    /// Selftests only: makes the write fail before anything is replaced.
    nonisolated(unsafe) static var failWriteForTesting = false
    /// Selftests only: the file is replaced, but its folder cannot be
    /// flushed (the rename is not known to be durable).
    nonisolated(unsafe) static var failFlushForTesting = false
    /// Selftests only: runs with the lock held, after the read and before
    /// the write (the other writer's order at the lock).
    nonisolated(unsafe) static var holdingLockForTesting: (() -> Void)?

    /// How long a writer waits for the lock. The other writer holds it for
    /// one read, one comparison and one write.
    static let lockWaitSeconds = 2.0

    static func decode(_ stored: HostStored<Data>) -> HostStored<Record> {
        switch stored {
        case .absent: return .absent
        case .notKnown: return .notKnown
        case .value(let data):
            guard let record = try? JSONDecoder().decode(Record.self, from: data), record.schema == 1,
                  record.counter >= 1, record.desired == stopped || record.desired == running else { return .notKnown }
            return .value(record)
        }
    }

    /// The intent as it is stored now (no lock: one atomic file).
    static func read() -> HostStored<Record> { decode(HostFiles.read(HostFiles.intent)) }

    /// The stored generation, for replies: nil when absent or not known.
    static var counter: Int? { read().value?.counter }

    /// Pure: what an accepted stop with `requestID` writes over `current`.
    /// nil: nothing (the same request already wrote it).
    static func stopRecord(over current: Record?, requestID: String, now: Int) -> Record? {
        if let current, current.requestID == requestID, current.desired == stopped { return nil }
        return Record(desired: stopped, counter: (current?.counter ?? 0) + 1, writer: "cli", requestID: requestID, at: now)
    }

    /// A hosted Briglia is about to accept a stop: read, decide and write as
    /// one step under the lock, flushed before it returns. Without the lock
    /// nothing is decided: a writer that holds it may be about to replace
    /// what a read would show.
    static func writeStop(requestID: String, now: Int = Int(Date().timeIntervalSince1970)) -> StopWrite {
        // (Never through a link: the folder, the lock and the record are
        // plain, or nothing is created or written and the stop is not.)
        guard (try? HostFiles.requirePlain(HostFiles.directory, folder: true)) != nil,
              (try? HostFiles.requirePlain(HostFiles.intentLock, folder: false)) != nil,
              (try? HostFiles.requirePlain(HostFiles.intent, folder: false)) != nil,
              (try? HostFiles.ensureDirectory()) != nil else { return .failed }
        guard case .acquired(let lock) = ProfileFileLock.take(HostFiles.intentLock, waitSeconds: lockWaitSeconds, noFollow: true) else {
            return .failed
        }
        defer { lock.release() }
        let current: Record?
        switch read() {
        case .notKnown: return .failed
        case .absent: current = nil
        case .value(let record): current = record
        }
        holdingLockForTesting?()
        guard let next = stopRecord(over: current, requestID: requestID, now: now) else {
            // This request's own generation is in the file. An earlier try
            // may have left it there with its folder not flushed: flush
            // once more before leaning on it.
            guard !failFlushForTesting, (try? PrivateStorage.fsyncDirectory(HostFiles.directory.path)) != nil else { return .failed }
            return .alreadyDone(counter: current?.counter ?? 0)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard !failWriteForTesting, let data = try? encoder.encode(next) else { return .failed }
        do {
            try PrivateStorage.writeAtomicallyPhased(data, to: HostFiles.intent, mode: 0o600)
            if failFlushForTesting { throw PrivateStorage.ReplacedButNotDurable(underlying: CocoaError(.fileWriteUnknown)) }
            return .written(counter: next.counter)
        } catch is PrivateStorage.ReplacedButNotDurable {
            // The new file is in place but its folder was not flushed: one
            // more try; then this rename is not a durable stop.
            if !failFlushForTesting, (try? PrivateStorage.fsyncDirectory(HostFiles.directory.path)) != nil {
                return .written(counter: next.counter)
            }
            return .failed
        } catch {
            return .failed
        }
    }
}
