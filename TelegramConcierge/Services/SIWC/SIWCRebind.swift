import Foundation

/// Operation-start maintenance only. A renewal changes the generation.
/// A confirmed shared switch changes the complete binding, conditional
/// on the same assistant still having the selection that was approved.
enum SIWCRebind {
    /// Bounded lock wait on a request path (never the full 45 s).
    static let lockWait: TimeInterval = 5

    /// Selftest seam: runs between reading the store and the secrets commit.
    nonisolated(unsafe) static var beforeCommitForTesting: (() -> Void)?

    static func followSwitch(_ selection: ChatGPTRoute.Selection, clientId: String, identity: String,
                             store: SIWCStore, stored: [String: String]?) throws -> String {
        let refused = SIWCError(.signInRequired, SubscriptionSharing.differentAccountMessage(changedBy: nil))
        guard SettingsCapture.current == nil else { throw refused }
        return try store.lockedSync(wait: lockWait) {
            guard let regs = try store.readRegistrations(), regs.active == clientId, let reg = regs.registration(clientId),
                  SIWCEndpoint.identityFingerprint(clientId: clientId, sub: reg.sub) == identity,
                  let file = try store.readTokens(), let record = file.record(clientId),
                  store.usability(record, registration: reg, key: try store.integrityKey(create: false)) == .usable,
                  !SIWCFence.shared.isFenced(SIWCFence.key(store: store.directory, clientId: clientId)) else { throw refused }
            beforeCommitForTesting?()
            _ = try SettingsSupersede.$maintenanceWrite.withValue(true) {
                try KeychainHelper.conditionalTransaction { s in
                    guard ChatGPTRoute.resolve(stored: s) == .siwc(selection),
                          SIWCSharedSwitch.permits(selection, store: store, registrations: regs, file: file),
                          (s[SubscriptionSharing.scopeKey] ?? "shared") == "shared",
                          stored.map({ SettingsKeyRoles.routeDigest($0) == SettingsKeyRoles.routeDigest(s) }) ?? true
                    else { throw refused }
                    s[ChatGPTRoute.siwcRegistrationKey] = SIWCEndpoint.registrationFingerprint(clientId: clientId)
                    s[ChatGPTRoute.siwcIdentityKey] = identity
                    s[ChatGPTRoute.siwcGenerationKey] = record.generation
                }
            }
            return record.generation
        }
    }

    static func rebind(_ selection: ChatGPTRoute.Selection, clientId: String, store: SIWCStore) throws -> String {
        // Preparing or evaluating a settings change: no write may happen
        // here (the overlay or a pure resolver is reading).
        guard SettingsCapture.current == nil else { return selection.generation }
        return try store.lockedSync(wait: lockWait) { () throws -> String in
            guard let registrations = try store.readRegistrations(), registrations.active == clientId,
                  let registration = registrations.registration(clientId),
                  SIWCEndpoint.registrationFingerprint(clientId: clientId) == selection.registrationFingerprint,
                  SIWCEndpoint.identityFingerprint(clientId: clientId, sub: registration.sub) == selection.identityFingerprint else {
                throw SIWCError(.signInRequired, SubscriptionSharing.differentAccountMessage(changedBy: nil))
            }
            guard let file = try store.readTokens(), file.pendingLogin == nil, let record = file.record(clientId),
                  record.generation != selection.generation,
                  store.usability(record, registration: registration, key: try store.integrityKey(create: false)) == .usable else {
                return selection.generation
            }
            beforeCommitForTesting?()
            var rebound = false
            try SettingsSupersede.$maintenanceWrite.withValue(true) {
                try KeychainHelper.conditionalTransaction { s in
                    guard s[ChatGPTRoute.routeKey] == "siwc",
                          s[ChatGPTRoute.siwcRegistrationKey] == selection.registrationFingerprint,
                          s[ChatGPTRoute.siwcIdentityKey] == selection.identityFingerprint,
                          s[ChatGPTRoute.siwcGenerationKey] == selection.generation else { return }
                    s[ChatGPTRoute.siwcGenerationKey] = record.generation
                    rebound = true
                }
            }
            return rebound ? record.generation : selection.generation
        }
    }
}
