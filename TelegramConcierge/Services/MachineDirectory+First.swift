import BrigliaLink
import Foundation

extension AssistantCharacter {
    /// The name a character comes with; the user can change it.
    var suggestedName: String { rawValue.capitalized }
}

extension MachineDirectory {
    /// The first assistant's character, and whether setup may still ask for it
    /// and its name: only on a new installation, before a name is stored or
    /// Briglia has started once. Reads only, takes no lock. nil: can't be read
    /// now, which is never "new".
    func firstAssistant() -> (character: AssistantCharacter, isNew: Bool)? {
        guard AssistantProfile.isDefault, let settings = try? KeychainHelper.strictSnapshot(),
              let known = try? Registry.exists(paths) || Registry.readFile(paths.firstAssistant, limit: 4096) != nil,
              var doc = try? Registry.read(paths) ?? Self.solo(paths, name: AssistantName.defaultName, initialize: true),
              (try? Self.assign(&doc)) != nil,
              let character = doc.record(AssistantProfile.defaultName)?.character.flatMap(AssistantCharacter.init(rawValue:))
        else { return nil }
        // Earlier versions could run without storing either.
        let used = FileManager.default.fileExists(atPath: StoragePaths.dataRoot.appendingPathComponent("conversation.json").path)
        return (character, !known && !used && settings[KeychainHelper.assistantNameKey] == nil)
    }
}
