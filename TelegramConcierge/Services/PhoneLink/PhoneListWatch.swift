import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The assistants of this computer as the phones last saw them. A phone
/// asks for the list when it opens and when it is told that something
/// changed. An assistant that becomes ready, stops or crashes does so in
/// its own process, whoever started it: the Mac app, this Briglia or
/// `daemon --all`. Only its own files and locks show that for all three,
/// so the first assistant looks at them while a phone is there.
struct PhoneListWatch {
    struct Row: Equatable {
        /// Free and working are the same here: they change with every message.
        enum State { case unknown, on, off, failed }
        let id: String
        let generation: String
        let name: String
        let character: String
        var key: LinkPublicKey?
        var state: State

        init(id: String, generation: String, name: String, character: AssistantCharacter,
             key: LinkPublicKey?, state: ComputerDirectory.State) {
            self.id = id
            self.generation = generation
            self.name = name
            self.character = character.rawValue
            self.key = key
            switch state {
            case .working, .free: self.state = .on
            case .off: self.state = .off
            case .failed: self.state = .failed
            case .unknown: self.state = .unknown
            }
        }
    }

    /// Nil until a phone got the list: before that there is nothing to tell.
    private(set) var rows: [Row]? { didSet { if rows != oldValue { quick = Self.quickLooks } } }
    /// Looks at every tick (a second) that are left while an assistant starts.
    private var quick = 0
    static let quickLooks = 60
    static let calmTicks = 5
    static let retryTicks = 3

    /// Phones that a hint is owed to as soon as the list can be read, and the
    /// tick it may go out at. A phone that was told and still got no list is
    /// told again a minute later at the earliest, so this never makes a loop.
    private var owed: [String: Int] = [:]
    private var hinted: Set<String> = []

    mutating func wantsLook(tick: Int) -> Bool {
        guard let rows else { return false }
        if quick > 0, rows.contains(where: { $0.state == .unknown || $0.key == nil }) {
            quick -= 1
            return true
        }
        return tick % Self.calmTicks == 0
    }

    /// Whether the phones should ask again. What can't be seen just now
    /// keeps what was known of it.
    mutating func saw(_ now: [Row]) -> Bool {
        guard let before = rows else { return false }
        let known = now.map { row in
            guard let old = before.first(where: { $0.id == row.id && $0.generation == row.generation }) else { return row }
            var row = row
            if row.state == .unknown { row.state = old.state }
            row.key = row.key ?? old.key
            return row
        }
        rows = known
        return known != before
    }

    /// A phone got this list. True when the other phones know an older one.
    mutating func told(_ list: ComputerDirectory, to phone: String) -> Bool {
        // The first assistant is the one that answers.
        let now = list.entries.map {
            Row(id: $0.identity.id, generation: $0.identity.generation, name: $0.name, character: $0.character,
                key: $0.identity.key, state: $0.identity.isMain ? .free : $0.state)
        }
        got(phone)
        let news = saw(now)
        rows = now
        return news
    }

    /// Its question was answered in full.
    mutating func got(_ phone: String) {
        owed[phone] = nil
        hinted.remove(phone)
    }

    /// Its question ended without the list.
    mutating func missed(by phone: String, tick: Int) {
        if owed[phone] == nil { owed[phone] = hinted.contains(phone) ? tick + Self.quickLooks : tick }
    }

    mutating func owe(_ phones: Set<String>, tick: Int) { for phone in phones { owed[phone] = tick } }

    func due(among present: Set<String>, tick: Int) -> Set<String> {
        present.filter { owed[$0].map { $0 <= tick } == true }
    }

    mutating func hint(_ phones: Set<String>) {
        for phone in phones { owed[phone] = nil }
        hinted.formUnion(phones)
    }

    /// Name, place and time of a file. Any write or replacement changes it.
    struct Mark: Equatable {
        private let node: HostDir.FileIdentity
        private let size: Int64, seconds: Int, nanoseconds: Int

        init?(_ file: URL) {
            var info = stat()
            guard lstat(file.path, &info) == 0 else { return nil }
            #if canImport(Glibc)
            let changed = info.st_ctim
            #else
            let changed = info.st_ctimespec
            #endif
            node = HostDir.FileIdentity(info)
            size = Int64(info.st_size)
            seconds = changed.tv_sec
            nanoseconds = changed.tv_nsec
        }
    }

    private var roster: (marks: [Mark?], value: MachineDirectory.Roster)?
    private var extras: [String: (marks: [Mark?], lock: UnleasedInstances.LockProbe, row: Row)] = [:]
    /// Rows read from their files, for the check.
    private(set) var reads = 0

    /// Read-only. Nil while the list itself is being changed. This runs for
    /// as long as a phone is open, also on a small computer: only a file with
    /// a new time is read again. The lock of each assistant is tried every
    /// time, because a crash frees it and changes no file.
    mutating func look(main key: LinkPublicKey) -> [Row]? {
        let paths = AssistantRegistry.Paths.live
        // The settings hold the name of a first assistant that is alone.
        let marks = [paths.registry, paths.firstAssistant, StoragePaths.configRoot.appendingPathComponent("secrets.json")].map(Mark.init)
        if roster?.marks != marks {
            guard let value = try? MachineDirectory().status() else { return nil }
            roster = (marks, value)
        }
        guard let members = roster?.value.members, let first = members.first else { return nil }
        let failures = Mark(paths.root.appendingPathComponent(ExtrasRunner.NotStarted.file))
        return members.map { member in
            guard member.id != first.id else {
                return Row(id: member.id, generation: member.generation, name: member.name, character: member.character,
                           key: key, state: .free)
            }
            let extra = DirectoryIdentity(profile: member.id, generation: member.generation, main: first.generation, name: member.name)
            return look(at: extra, character: member.character, failures: failures)
        }
    }

    private mutating func look(at extra: DirectoryIdentity, character: AssistantCharacter, failures: Mark?) -> Row {
        let marks = [Mark(extra.document), Mark(extra.data.appendingPathComponent("instance.lock")), failures]
        let lock = UnleasedInstances.probe(extra.data)
        if let old = extras[extra.profile], old.marks == marks, old.lock == lock, [.on, .off].contains(old.row.state),
           old.row.generation == extra.generation, old.row.name == extra.name, old.row.character == character.rawValue {
            return old.row
        }
        reads += 1
        let row = Row(id: extra.profile, generation: extra.generation, name: extra.name, character: character, key: extra.knownKey,
                      state: DirectoryActivity.extra(extra, executable: UpgradeService.executableURL.path))
        extras[extra.profile] = (marks, lock, row)
        return row
    }
}
