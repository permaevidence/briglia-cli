import BrigliaLink
import Foundation

/// The computer's list of phones can't be read: what counts as that, what
/// repairs it, and that the user is told once.
extension Stage4Harness {
    func phoneListSection() async {
        do { try phoneListFiles() } catch { check("PL0 fixture", false, "\(error)") }

        let manager = await freshManager()
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        func after(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }
        // (The start of the text: Telegram gets the rest formatted.)
        func told(_ problem: PhoneListNotice.Problem) -> Int {
            let opening = String(problem.text(MenuEnvironment.defaultLanguage()).prefix(40))
            return api.texts().filter { $0.hasPrefix(opening) }.count
        }
        manager._svSetPairedChatId(Int(Self.ownerId))
        api.clear()
        await manager.notePhoneList(.others, now: after(0))
        await manager.notePhoneList(nil, now: after(200))
        await manager.notePhoneList(.others, now: after(310))
        await manager.notePhoneList(.others, now: after(600))
        check("PL5 a list that can be read again in between is not told", told(.others) == 0)
        await manager.notePhoneList(.others, now: after(610))
        await manager.notePhoneList(.others, now: after(5_000))
        check("PL6 a list that stays unreadable is told once, on Telegram", told(.others) == 1)
        await manager.notePhoneList(nil, now: after(5_100))
        await manager.notePhoneList(.all, now: after(5_200))
        await manager.notePhoneList(.all, now: after(5_500))
        check("PL7 a later episode is told again", told(.all) == 1)
    }

    private func phoneListFiles() throws {
        typealias File = PhonePrivateFile
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("phone-list-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let key = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let phone = try LinkPublicKey(hex: "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        let list = PhoneMainMembership(root: base.appendingPathComponent("data"), identity: .init(stamp: { "same" }, readOwn: { key }),
                                       registry: base.appendingPathComponent("shared"), storeLock: nil)
        try PrivateStorage.ensureDirectory(base)
        try PrivateStorage.ensureDirectory(list.root)
        try PrivateStorage.ensureDirectory(list.registry)
        try AssistantRegistry.withLock(.init(root: list.registry)) { doc in
            doc = AssistantRegistry.Document(version: 1, records: [AssistantRegistry.newRecord(name: "default", displayName: "Bree"),
                                              AssistantRegistry.newRecord(name: "work", displayName: "Work")])
        }
        try File.write(Data("""
        {"v":1,"wipe":2,"pairings":4,"retired":[],"devices":[
        {"key":"\(phone.hex)","paired":5,"name":"Phone","pairing":4,
        "counter":0,"acked":0,"floor":0,"cutoff":0,"wipeAcked":2}]}
        """.utf8), list.pairings)
        func readable() -> Bool { (try? list.current())?.main.active[phone] == 4 }
        list.refresh(key: key)
        let first = try list.record()?.identity
        check("PL1 the published list can be read", readable() && first != nil)
        let held = try File.lock(list.lockURL, exclusive: true)
        check("PL2 a list another process is using is not an unreadable one", readable())
        held.release()
        list.forgetUnreadable()
        check("PL3 a reset keeps a readable list for the next publication", (try? list.record())?.identity == first)
        try File.write(Data("{}".utf8), list.document)
        list.refresh(key: key)
        let damaged = !readable()
        list.forgetUnreadable()
        list.refresh(key: key)
        check("PL4 a damaged list stays unreadable until a reset, which starts a new one",
              damaged && readable() && (try? list.record())?.identity != first)
    }
}
