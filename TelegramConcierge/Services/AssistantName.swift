import BrigliaLink
import Foundation

/// The assistant's own name (the persona name, `assistant_name`, default
/// "Bree"), shared by the menu and `/assistantname` (MULTI_ASSISTANT_PLAN
/// §24, §28.2, §28.6 S4-P6). With several assistants it is also the
/// registry's `displayName` and must be unique (case-insensitive). One write
/// path:
/// - default: `machine/identity-tx.lock` first, then the registry presence is
///   checked (so a first `profiles add` cannot seed a stale name);
/// - no registry: the secret only (today's storage);
/// - registry: stage the new name and character under registry.lock, save
///   the mirror under secrets.lock, then publish before releasing the lock.
///   Startup reconciliation heals a crash between the two replacements.
/// - an offline setter (not the profile's running assistant) refuses while
///   the profile has a live or unidentifiable assistant lease, probed in the
///   same registry critical section (§5.6 "who may change"). A change that
///   is only prepared goes to the running assistant, which saves it.
enum AssistantName {
    static let maxLength = 40
    // Both room delivery and Mind validate the exact stored UTF-8 bytes.
    static let maxUTF8Bytes = 1024
    static let defaultName = "Bree"
    static let confirmToken = "confirm"

    enum Validation: Equatable {
        case valid(String)
        case empty, tooLong, tooManyBytes, control, reserved
    }

    static func validate(_ raw: String) -> Validation {
        let result = validateStored(raw)
        if case .valid(let name) = result {
            if name.utf8.count > maxUTF8Bytes { return .tooManyBytes }
            if name.unicodeScalars.contains(where: CharacterSet.newlines.contains) { return .control }
        }
        return result
    }

    static func isExact(_ name: String) -> Bool {
        guard name.utf8.count <= maxUTF8Bytes, case .valid(let value) = validate(name) else { return false }
        return value.utf8.elementsEqual(name.utf8)
    }

    static func strictCurrent() throws -> String {
        let stored = try KeychainHelper.strictSnapshot()
        return current { stored[$0] }
    }

    // Reconciliation must still recognize names chosen before the byte limit.
    private static func validateStored(_ raw: String) -> Validation {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return .empty }
        if name.count > maxLength { return .tooLong }
        if name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return .control }
        if name.lowercased() == confirmToken { return .reserved }
        return .valid(name)
    }

    struct Refusal: Error, CustomStringConvertible, LocalizedError {
        let description: String
        /// Another change of an assistant holds the lock just now.
        let isBusy: Bool
        init(_ d: String, busy: Bool = false) { description = d; isBusy = busy }
        var errorDescription: String? { description }
    }

    static let runningMessage = "This assistant is running; rename it from its own chat (/assistantname) or menu, or stop it first. / Questo assistente è in funzione; rinominalo dalla sua chat (/assistantname) o dal suo menu, oppure fermalo prima."

    static let olderMessage = "This assistant still runs an earlier version of Briglia. Restart it, then try again. / Questo assistente usa ancora una versione precedente di Briglia. Riavvialo, poi riprova."

    static func takenMessage(_ name: String) -> String {
        "Another assistant is already called ‘\(name)’ — choose a different name. / Un altro assistente si chiama già ‘\(name)’: scegli un altro nome."
    }

    static func invalidMessage(_ v: Validation) -> String {
        switch v {
        case .empty: return "The name can't be empty. / Il nome non può essere vuoto."
        case .tooLong: return "The name is longer than \(maxLength) characters. / Il nome supera \(maxLength) caratteri."
        case .tooManyBytes: return "Shorten the name to at most \(maxUTF8Bytes) UTF-8 bytes. Try fewer accents or simpler emoji. / Accorcia il nome a un massimo di \(maxUTF8Bytes) byte UTF-8. Prova con meno accenti o emoji più semplici."
        case .control: return "The name contains invisible control characters. / Il nome contiene caratteri di controllo."
        case .reserved: return "\"confirm\" is the command's confirmation word and can't be a name. / \"confirm\" è la parola di conferma del comando e non può essere un nome."
        case .valid: return ""
        }
    }

    /// The stored name, or "Bree".
    static func current(load: (String) -> String? = { KeychainHelper.load(key: $0) }) -> String {
        let v = (load(KeychainHelper.assistantNameKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? defaultName : v
    }

    /// Set the selected profile's name, and its character when one is given.
    /// Returns the stored name.
    @discardableResult
    static func set(_ raw: String, character: AssistantCharacter? = nil,
                    mode: IdentityChange.Mode = IdentityChange.processMode,
                    profile: String = AssistantProfile.selectedName,
                    paths: AssistantRegistry.Paths = .live,
                    identityLockURL: URL? = nil,
                    ownLease: String? = MemberEntry.current?.uuid,
                    save: (String) throws -> Void = { try KeychainHelper.save(key: KeychainHelper.assistantNameKey, value: $0) },
                    leaseDirectory: ((AssistantRegistry.Record) -> URL?)? = nil) throws -> String {
        guard case .valid(let name) = validate(raw) else { throw Refusal(invalidMessage(validate(raw))) }
        if let capture = SettingsCapture.current {
            // Setup API preparation can fail or be superseded. Only its
            // overlay is writable until the settings owner decides.
            if let doc = try AssistantRegistry.read(paths) {
                guard let row = doc.record(profile), row.state == "active" else { throw MachineDirectory.Failure.busy }
                // A running assistant saves the prepared name itself. One of
                // an older release would leave it out of the list of names.
                let leases = leaseDirectory.map { $0(row) } ?? MemberLeases.directory(profile: profile, generation: row.generation)
                if mode == .offline, let dir = leases, MemberLeases.users(dir, assistantsOnly: true, except: ownLease)
                    .contains(where: { ($0.sidecar?.releaseSequence ?? 0) < ReleaseSequence.compiled }) {
                    throw Refusal(olderMessage)
                }
                if AssistantRegistry.displayNameTaken(name, in: doc, excluding: profile) {
                    throw Refusal(takenMessage(name))
                }
                capture.recordNameGeneration(row.generation)
            } else if profile != AssistantProfile.defaultName { throw MachineDirectory.Failure.unavailable }
            try save(name)
            if let character { capture.recordCharacter(character.rawValue) }
        } else {
            try MachineDirectory(paths: paths).change(profile: profile, name: name, character: character,
                mode: mode, identityLockURL: identityLockURL, ownLease: ownLease, leaseDirectory: leaseDirectory,
                save: save)
        }
        return name
    }

    /// An extra's `profile.json` mirrors the name (best effort: the registry
    /// and the secret are authoritative).
    static func updateMetadata(profile: String, name: String) {
        defer { if profile == AssistantProfile.selectedName { DirectoryIdentity.refresh() } }
        guard var meta = AssistantProfile.readMetadata(profile), !meta.displayName.utf8.elementsEqual(name.utf8),
              let data = try? AssistantProfile.encodeMetadata({ meta.displayName = name; return meta }()) else { return }
        try? PrivateStorage.writeAtomically(data, to: AssistantProfile.metadataURL(profile), mode: 0o600)
    }

    enum ReconcileResult: Equatable { case unchanged, adopted(String), unavailable(String) }

    /// Startup (several assistants): the registry's `displayName` is the
    /// reservation, so the stored name and an extra's `profile.json` follow
    /// it (a crash between the record write and the secret write).
    @discardableResult
    static func reconcile(profile: String = AssistantProfile.selectedName, paths: AssistantRegistry.Paths = .live,
                          load: (String) -> String? = { KeychainHelper.load(key: $0) },
                          save: (String) throws -> Void = { try KeychainHelper.save(key: KeychainHelper.assistantNameKey, value: $0) }) -> ReconcileResult {
        guard AssistantRegistry.exists(paths) else { return .unchanged }
        var result = ReconcileResult.unchanged
        do {
            try AssistantRegistry.withLock(paths) { doc in
                guard let d = doc, let r = d.record(profile), r.state == "active",
                      case .valid(let name) = validateStored(r.displayName) else { return }
                if profile != AssistantProfile.defaultName, profile == AssistantProfile.selectedName,
                   let generation = MemberEntry.generation, generation != r.generation {
                    throw MachineDirectory.Failure.stale
                }
                let stored = (load(KeychainHelper.assistantNameKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !stored.utf8.elementsEqual(name.utf8) {
                    try save(name)
                    result = .adopted(name)
                }
                if profile != AssistantProfile.defaultName, paths.root == AssistantRegistry.Paths.live.root {
                    updateMetadata(profile: profile, name: r.displayName)
                }
            }
        } catch {
            return .unavailable("\(error)")
        }
        return result
    }
}
