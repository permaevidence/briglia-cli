import BrigliaLink
import Foundation

// `manager-status`. With the real manager: the phone is told when a task
// begins and when it ends, also when it has long been quiet with its app
// open; a task right after another shows as one, and the last word is true.

extension PhoneManagerLab {
    private func told(_ phone: TransportPhone) -> [String] {
        sgNotices(phone).filter { $0.type == .status }.compactMap { $0.text("state") }
    }

    func workStatus() async {
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink, let key = service.snapshot().devices.first?.key else {
            log.check("WT0 a phone paired", false); return
        }
        h.server.script([MidturnHarness.chatText("WT1 answered")])
        _ = try? await phone.simulator.say("WT1 a task")
        let ended = await transportEventually(20) { self.told(phone).last == "idle" }
        _ = await manager._testAwaitIdle()
        log.check("WT1 the phone is told once that a task begins and once that it ended, without any content",
                  ended && told(phone) == ["working", "idle"] && !manager.hostActivity.working
                      && !sgNotices(phone).contains { $0.type == .status && $0.has("text") }, "\(told(phone))")

        manager._testSetActiveRunPlaceholder(true)
        let began = await transportEventually(10) { self.told(phone).count == 3 }
        manager._testSetActiveRunPlaceholder(false)
        await transportPause(0.2)
        manager._testSetActiveRunPlaceholder(true)
        await transportPause(1.6)
        let between = told(phone)
        manager._testSetActiveRunPlaceholder(false)
        let over = await transportEventually(10) { self.told(phone).last == "idle" }
        await transportPause(0.4)
        log.check("WT2 a task that begins right after another shows as one, and its end is told",
                  began && over && between == ["working", "idle", "working"] && told(phone) == between + ["idle"],
                  "between \(between) at the end \(told(phone))")

        // Nobody heard for ten minutes: only whoever has the app open is told.
        let counter = service.snapshot().devices.first?.counter
        func quietTask(_ app: String) async -> (heard: Bool, words: [String]) {
            let before = told(phone).count
            try? await phone.simulator.presence(app)
            _ = await transportEventually(5) { service.delivery.isOpen(key) == (app == "active") }
            clock.advance(seconds: 600)
            let heard = service.isConnected(key)
            manager._testSetActiveRunPlaceholder(true)
            await transportPause(0.5)
            manager._testSetActiveRunPlaceholder(false)
            // An end is told after a second, and then has 2.5 to arrive.
            await transportPause(3.5)
            return (heard, Array(told(phone).dropFirst(before)))
        }
        let open = await quietTask("active")
        let left = await quietTask("background")
        log.check("WT3 a phone that was quiet for ten minutes is told with its app open and not after it left, and nothing is kept for it",
                  !open.heard && open.words == ["working", "idle"] && !left.heard && left.words.isEmpty
                      && counter != nil && service.snapshot().devices.first?.counter == counter,
                  "open \(open) left \(left)")

        // The link starts while the assistant already works.
        let next = await fresh()
        next._testSetActiveRunPlaceholder(true)
        guard let late = await pair(next) else {
            next._testSetActiveRunPlaceholder(false)
            log.check("WT4p a phone paired during a task", false); return
        }
        await sgStateGet(late, "wt4", ["status"])
        let state = await sgAwaitState(late, "wt4")
        next._testSetActiveRunPlaceholder(false)
        let free = await transportEventually(10) { self.told(late) == ["idle"] }
        log.check("WT4 a phone that connects in the middle of a task reads that it runs, and is told when it ends",
                  state?.value("sections")?.member("status")?.member("activity")?.stringValue == "working" && free, "\(told(late))")
    }
}
