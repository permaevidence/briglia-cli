import Foundation

/// Local setup-api only. All answers go through SetupAPICore.emit, including
/// transport failures (64). A valid object with a refused operation exits 0.
/// Missing output, unknown and incomplete require fresh status. Never infer
/// completion from the existence of a record or a process exit code.
enum ExtrasAPI {
    typealias Failure = ExtrasRunner.Failure
    enum Action: String, Codable {
        case status, start, stop, retry, drain
        var running: Bool? {
            switch self {
            case .status: return nil
            case .start, .retry: return true
            case .stop, .drain: return false
            }
        }
    }

    struct Input {
        let action: Action
        let id: String
        let owner: String
        let main: String
        let counter: Int
        let root: String
        let instance: String?
        let profile: String?
        let generation: String?

        init(_ fields: [String: StrictJSON.Value]) throws {
            func string(_ key: String) -> String? {
                if case .string(let value) = fields[key] { return value }
                return nil
            }
            guard fields["v"] == .int(1), let verb = string("action"), let action = Action(rawValue: verb),
                  let id = string("request_id"), HostContext.isInstanceID(id),
                  let owner = string("owner"), HostContext.isInstanceID(owner), id != owner,
                  let main = string("main_generation"), UUID(uuidString: main) != nil,
                  case .int(let counter) = fields["counter"], counter > 0,
                  let root = string("data_root"), root.hasPrefix("/"), !root.utf8.contains(0)
            else { throw Failure.invalid }
            var keys: Set<String> = ["v", "action", "request_id", "owner", "main_generation", "counter", "data_root"]
            if action == .retry || action == .stop || (action == .status && fields["instance"] != nil) {
                guard let target = string("instance"), HostContext.isInstanceID(target), target != owner else { throw Failure.invalid }
                keys.insert("instance")
            }
            if action == .retry {
                guard let name = string("profile"), AssistantProfile.isUsableExtraName(name),
                      let generation = string("generation"), UUID(uuidString: generation) != nil else { throw Failure.invalid }
                keys.formUnion(["profile", "generation"])
            }
            guard keys == Set(fields.keys) else { throw Failure.invalid }
            self.action = action
            self.id = id
            self.owner = owner
            self.main = main
            self.counter = counter
            self.root = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            instance = string("instance")
            profile = string("profile")
            generation = string("generation")
        }

        var command: ExtrasRunner.Command {
            .init(action: action, id: id, counter: counter, profile: profile, generation: generation)
        }

        func launch(_ binding: ExtrasRunner.Binding?) -> ExtrasRunner.Launch {
            .init(owner: owner, mainGeneration: main, drainOnly: action == .drain, binding: binding)
        }
    }

    /// `independent`: our own runner from Terminal looks after the extras.
    /// `leaving`: it has been told to end them at once.
    enum State: String { case absent, running, stopping, stopped, independent, leaving, foreign, unknown }

    struct Result {
        let state: State
        var instance: String? = nil
        var children: [ExtrasRunner.Row] = []

        func json(_ input: Input) throws -> [String: Any] {
            var out: [String: Any] = ["ok": true, "v": 1, "request_id": input.id, "counter": input.counter,
                                      "main_generation": input.main, "state": state.rawValue]
            if state == .running || state == .stopping {
                guard let instance, HostContext.isInstanceID(instance), instance != input.owner else { throw Failure.unavailable }
                out["instance"] = instance
            }
            out["children"] = try children.map { child -> [String: Any] in
                guard AssistantProfile.isUsableExtraName(child.profile), UUID(uuidString: child.generation) != nil
                else { throw Failure.unavailable }
                var row: [String: Any] = ["profile": child.profile, "generation": child.generation,
                                          "enabled": child.enabled, "state": child.state.rawValue]
                if let instance = child.instance {
                    guard HostContext.isInstanceID(instance), instance != input.owner,
                          child.state == .running || child.state == .stopping else { throw Failure.unavailable }
                    row["instance"] = instance
                }
                return row
            }
            return out
        }
    }

    static func error(_ code: Failure, id: String? = nil) -> [String: Any] {
        var out: [String: Any] = ["ok": false, "v": 1, "code": code.rawValue]
        if let id { out["request_id"] = id }
        return out
    }

    static let maxBytes = 16_384

    static func readInput(_ handle: FileHandle) throws -> Data {
        var data = Data()
        while data.count <= maxBytes {
            guard let next = try handle.read(upToCount: maxBytes + 1 - data.count), !next.isEmpty else { break }
            data.append(next)
        }
        return data
    }

    static func handle(_ data: Data, isDefault: Bool, execute: (Input) throws -> Result)
        -> (payload: [String: Any], exit: Int32) {
        guard data.count <= maxBytes, let text = String(data: data, encoding: .utf8),
              case .object(let pairs) = try? StrictJSON.parse(text) else { return (error(.invalid), 64) }
        let fields = Dictionary(uniqueKeysWithValues: pairs)
        var id: String?
        if case .string(let request) = fields["request_id"], HostContext.isInstanceID(request),
           fields["owner"] != .string(request) { id = request }
        do {
            guard isDefault else { throw Failure.invalid }
            let input = try Input(fields)
            return (try execute(input).json(input), 0)
        } catch let failure as Failure { return (error(failure, id: id), 0) }
        catch EnrollmentWait.updating { return (error(.busy, id: id), 0) }
        catch { return (Self.error(.unavailable, id: id), 0) }
    }
}

extension ExtrasRunner {
    /// A mailbox delivery gets a new challenge. The caller operation id
    /// stays the same across deliveries and is covered by the proof.
    struct Command: Codable, Equatable {
        let action: ExtrasAPI.Action
        let id: String
        let counter: Int
        let profile: String?
        let generation: String?
        var replay = false

        var message: String {
            "/\(action.rawValue)/\(id)/\(counter)/\(profile ?? "")/\(generation ?? "")/\(replay)"
        }

        var original: Command {
            var value = self
            value.replay = false
            return value
        }
        var valid: Bool {
            guard HostContext.isInstanceID(id), counter > 0 else { return false }
            if action == .retry {
                guard let profile, let generation else { return false }
                return AssistantProfile.isUsableExtraName(profile) && UUID(uuidString: generation) != nil
            }
            return profile == nil && generation == nil
        }
    }
}
