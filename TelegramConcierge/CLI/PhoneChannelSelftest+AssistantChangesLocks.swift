import BrigliaLink
import Foundation

/// More of `phone-assistant-changes`: the list of assistants is in use.
extension AssistantChangesLab {
    /// Every answer with the AI choices holds the list for a moment, like
    /// this reader. That is never the answer to a change.
    func listInUse() async throws {
        phase = "the list of assistants is in use"
        func rename(_ id: String, _ old: String, _ new: String, held seconds: Double?) async throws -> Code? {
            let view = try await list()
            guard let row = view.entries.first(where: { $0.name == old }) else { throw ChangeProblem("\(old) is not in the list") }
            guard case .acquired(let reader) = ProfileFileLock.take(AssistantRegistry.Paths.live.lock, waitSeconds: 2, shared: true)
            else { throw ChangeProblem("the list could not be held") }
            defer { reader.release() }
            let request = try await submit(try operation(id, .edit(name: new, character: nil), view, row.identity))
            if let seconds {
                await transportPause(seconds)
                reader.release()
            }
            return await result(request)
        }
        let moment = try await rename("held-1", "Second", "Later", held: 1)
        let changed = try await names()
        log.check("AC18 a new name waits while the list of assistants is in use for a second",
                  moment == .applied && changed == ["First", "Later"], "\(moment?.rawValue ?? "none") \(changed)")
        // The later checks know it by its old name.
        if changed.contains("Later") { _ = try await rename("held-2", "Later", "Second", held: 0) }
        let long = try await rename("held-3", "Second", "Third", held: nil)
        let left = try await names()
        log.check("AC19 while the list of assistants stays in use a change is told to wait, and changes nothing",
                  long == .busy && left == ["First", "Second"], "\(long?.rawValue ?? "none") \(left)")
    }
}
