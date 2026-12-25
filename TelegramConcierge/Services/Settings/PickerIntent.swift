import BrigliaLink
import Foundation

/// Private owner metadata. Keep the canonical operation, never a listing,
/// a request validity token, or credentials from the preparation overlay.
struct PickerIntent: Codable, Sendable {
    let authority: UpgradeAuthority
    let body: String
    let phone: PhonePickerBinding?

    init(_ operation: AssistantOperation, authority: UpgradeAuthority, phone: PhonePickerBinding? = nil) {
        self.authority = authority
        self.phone = phone
        body = operation.json.encoded()
    }

    var operation: AssistantOperation? {
        guard let json = try? LinkJSON.parse(body, maximumBytes: 4096) else { return nil }
        var decoded = try? AssistantOperation(json: json)
        #if os(macOS) && SWIFT_PACKAGE
        if decoded == nil, authority == .app, phone == nil, AssistantProfile.isExtra,
           let row = json.member("target"), let target = try? AssistantIdentity(json: row), target.key == nil,
           target.id == AssistantProfile.selectedName,
           let hex = json.member("computer")?.stringValue, let computer = try? LinkPublicKey(hex: hex) {
            decoded = try? LocalExtraPicker(scope: .init(computer: computer, target: target)).decode(Data(body.utf8))
        }
        #endif
        guard let op = decoded, case .pick = op.action, op.json.encoded().utf8.elementsEqual(body.utf8) else { return nil }
        return op
    }

    // Outside the legacy request_id alphabet. The body (including the
    // target, choice and basis) is compared separately on every retry.
    static func isReceipt(_ id: String) -> Bool { id.hasPrefix("picker:") }

    func receiptID(for op: AssistantOperation) -> String? {
        let owner: [String]
        switch authority {
        case .app: owner = ["app"]
        case .phone(let device, let pairing, let generation, let link, let wipe, let epoch):
            guard link == op.target.key?.hex, generation > 0 else { return nil }
            owner = ["phone", device, pairing, String(generation), link, String(wipe), epoch ?? ""]
        default: return nil
        }
        let fields = owner + [op.computer.hex, op.operationID]
        return "picker:" + OpenRouterPinMap.sha256(LinkJSON.array(fields.map(LinkJSON.string)).encoded())
    }

    var digest: String { OpenRouterPinMap.sha256(body) }

    var isPhone: Bool {
        if case .phone = authority { return true }
        return false
    }

    func matches(_ change: PreparedChange) -> Bool {
        guard let op = operation, case .pick(let choice) = op.action else { return false }
        return change.origin == "picker_v2" && change.id == receiptID(for: op)
            && change.requestDigest == digest && choice.selection.provider == change.routePickerProvider
            && change.telegramRemoveGuard == nil && !change.wipeAgentMailInstall && change.webBackendMirror == nil
    }
}

/// One shared, secret-free change projection, updated in the same pending
/// document write as the claim/result (including supersession and recovery).
struct PickerReceipt: Codable {
    let id: String
    let body: String
    var code = "pending"

    mutating func settle(_ state: String, code reason: String?) {
        code = Self.outcome(state, code: reason)
    }

    static func outcome(_ state: String, code reason: String?) -> String {
        switch state {
        case "applied", "persisted": return "applied"
        case "dropped": return "stale"
        default: return reason ?? "failed"
        }
    }

    /// Whom the choice was made for. The app names an assistant that has no
    /// phone key yet without one.
    var scope: PickerService.Scope? {
        guard let json = try? LinkJSON.parse(body, maximumBytes: 4096), let row = json.member("target"),
              let target = try? AssistantIdentity(json: row), let hex = json.member("computer")?.stringValue,
              let computer = try? LinkPublicKey(hex: hex) else { return nil }
        return .init(computer: computer, target: target)
    }

    func change(for scope: PickerService.Scope) throws -> PickerSnapshot.Change? {
        let op = try AssistantOperation(json: LinkJSON.parse(body, maximumBytes: 4096))
        guard scope.matches(op), case .pick(let choice) = op.action else { return nil }
        return try .init(operationID: op.operationID, status: .init(rawValue: code) ?? .failed,
                         selection: choice.selection)
    }
}

extension SettingsCommitResult {
    static func pickerRefusal(_ code: AssistantOperationResult.Code) -> Self {
        var result = Self.refused("The AI selection could not be applied.")
        // Plain "conflict" means the prepared settings are stale.
        result.code = code == .conflict ? SettingsCallerRequests.conflictCode : code.rawValue
        return result
    }

    var pickerCode: AssistantOperationResult.Code {
        switch state {
        case .pending: return .pending
        case .applied: return .applied
        case .busy: return .busy
        default:
            switch code {
            case SettingsCallerRequests.conflictCode: return .conflict
            case "epoch", "conflict", "stale": return .stale
            case "admission", "revoked": return .revoked
            case "agent_busy", "busy": return .busy
            case "invalid": return .invalid
            case "unavailable": return .unavailable
            default: return .failed
            }
        }
    }
}
