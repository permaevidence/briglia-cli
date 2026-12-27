#!/usr/bin/env python3
"""Deliberate breaks for the phone channel's relay transport (stage S4).

Method (as scripts/phonelink_break_test.py): a scratch package is built from
copies of BrigliaLink, the transport sources (TelegramConcierge/Services/
PhoneLink, without the S0 build probe), the simulator command and the real
`__phone-transport-selftest` sources, with the repository's dependency
checkouts as path dependencies. The unmodified copy must pass every group
used (positive control). Then one mutation at a time is applied, the package
is rebuilt, and the NAMED check must be reported failed (a line starting
with the mark and the check's code), not merely a non-zero exit. A mutation
that does not compile, or whose anchor is not found exactly once, counts as
a failure of this script.

The scratch executable is the selftest, the simulator and the fake relay
under one root command, so the `sim` group starts children of the scratch
binary. What the transport uses from files that need the rest of the CLI has
a small stand-in here (SHIM): `PrivateStorage`, the owner-only atomic writer,
the settings store, `PhonePermission` and `PhoneRequestValidity`. No break is
about them.

Everything runs on the loopback interface. The repository is never modified.

Usage: python3 scripts/phone_transport_break_test.py [--only L1,L2] [--check-anchors] [--keep DIR] [--verbose]
       [--swiftpm-flag=FLAG ...]
"""
import argparse
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import break_matcher  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
S = "TelegramConcierge/Services/PhoneLink/"
C = "TelegramConcierge/CLI/"
ENDPOINT = S + "RelayEndpoint.swift"
LINE = S + "RelayLine.swift"
SET = S + "RelaySet.swift"
SERVER = S + "FakeRelayServer.swift"
SIM = S + "PhoneSimulator.swift"
COMMAND = C + "PhoneSimCommand.swift"
PHONE = "BrigliaLink/Sources/BrigliaLink/PhoneLink.swift"
EVENTS = "BrigliaLink/Sources/BrigliaLink/RelayEvents.swift"

SUPPORT = C + "PhoneTransportSelftest+Support.swift"

# S10: PhoneSimulator.swift uses BlossomClient and the transport selftest sets
# BlobHTTP.networkGuard (BlobTransport.swift), so both are part of the build.
BLOB = S + "BlobTransport.swift"
BLOSSOM = S + "BlossomClient.swift"
TRANSPORT = [ENDPOINT, LINE, SET, SERVER, SIM, BLOB, BLOSSOM]
# Every file of the selftest, so that a new one is part of the build too.
HOST = [COMMAND] + sorted(C + path.name for path in (ROOT / C).glob("PhoneTransportSelftest*.swift"))

LAUNCH = """        guard let wrap = wrapped(ticket.transmission) else {
            retire(key)
            return
        }
        ticket.wraps += 1
"""
STORE_FAILED = """                    report(.problem("an entry could not be stored"))
                    queue = machine.start()
                    continue
"""
ERASE_FAILED = """                    report(.problem("a chat could not be erased"))
                    postponeErasing()
                    continue
"""

QUEUED = """            guard machine.unanswered > before else {
                upkeep()
                throw error
            }
"""
UNDETERMINED = """            if indeterminate {
                // The link was readable when the operation began and is
                // not now: its own save reported the failure, and nothing
                // says whether the file took it. Memory still shows the
                // document from before, which proves nothing.
                pending = (operation, before)
                upkeep()
                throw Failure.undetermined
            }
"""
SUSPEND = """        guard let set else { return }
        self.set = nil
        relaysUp = 0
        closeAt = nil
        set.shut()
        report(.connectivity(up: 0))
"""
VOID = """            guard !indeterminate else {
                suspend()
                return
            }
"""
COALESCE = """        if case .connectivity(let up) = event {
            // The run of connectivity changes at the end of the queue.
            var wasDown = false
            while case .connectivity(let earlier)? = items.last?.event {
                if earlier == 0 { wasDown = true }
                items.removeLast()
            }
            if up > 0, wasDown { items.append(Received(event: .connectivity(up: 0), route: nil)) }
        }
"""
EXPIRED_GUARD = "        guard running, let entry = handed[index][eventID], entry.serial == serial else { return }\n"
PONG_GUARD = """            guard context.channel.isWritable else {
                owedPong = bytes
                line.withheldPong(attempt)
                return
            }
"""
CANCEL_HANDED = """        for index in handed.indices {
            for (eventID, entry) in handed[index] where entry.recipient.map({ LinkText.same($0, recipient.hex) }) == true {
                withdraw(eventID, relay: index)
            }
        }
"""
ERASE_GATE = "        guard !indeterminate, machine.mustErase else { return }\n"

# ---- third review (R8 to R11 and their family)
KEY_IDLE = (
    "            // Whatever link was in memory is not used while its key\n"
    "            // cannot be read: an unstarted one (`idle`) refuses every\n"
    "            // call by itself. The file is read when the key is.\n"
    "            machine = PhoneLink(device: key.publicKey, storage: store.linkStorage)\n"
    "            intake = LinkIntake()\n")
PAIR_GATE = (
    "        guard !indeterminate else {\n            upkeep()\n            throw Failure.unreadable\n        }\n"
    "        guard machine.currentPhase == .unpaired || machine.currentPhase == .pairing else { throw Failure.notReady }\n")
PAIR_UNGATED = "        guard machine.currentPhase == .unpaired || machine.currentPhase == .pairing else { throw Failure.notReady }\n"
START_RETIRE = "        retire()\n        if ticker == nil {\n"
LAST_LOOK = "        guard stillWanted(recipient) else { return false }\n"
LOOK_WITHDRAWN = (
    "        guard let recipient else { return true }\n        return !asks.contains { request in\n"
    "            guard case .cancel(let key) = request else { return false }\n            return LinkText.same(key.hex, recipient)\n        }\n")
LOOK_CLOSED = "        if closed { return false }\n        guard let recipient else { return true }\n"
TAKE_CLOSED = "            guard closed else { return request }\n            if case .end = request { return request }\n"
LAUNCH_SETTLE = "            self.launching = false\n            self.settle()\n"
HELD_LOOP = """        while usable(), !held.isEmpty {
            let item = held.removeFirst()
            let effects = finish(item)
            run(effects)
        }
"""
HELD_ARGUMENT = """        let waiting = held
        held = []
        for item in waiting { run(finish(item)) }
"""
HELD_ONCE = """        guard usable() else { return }
        while !held.isEmpty {
            let item = held.removeFirst()
            let effects = finish(item)
            run(effects)
        }
"""
REVIVE_RETIRE = (
    "        // The former transport first: it never goes on beside a link made\n"
    "        // again, whatever the recovery finds.\n        retire()\n")
START_TICKER = "        ticker?.cancel()\n        ticker = nil\n        self.relays = relays\n"

# (label, code of the check that must fail, file, old, new, group). `old`
# and `new` may be tuples of the same length: several replacements in the
# file, each anchor found exactly once (a guard that stands in two places).
BREAKS = [
    # ---- which address may be dialled, and how (RelayEndpoint)
    ("E1 production accepts ws://", "PE2", ENDPOINT,
     "        guard let address = RelayAddress(text) else { throw Refusal.notAnAddress }\n        guard address.secure else { throw Refusal.plaintext }\n        self.address = address\n        trust = .system\n",
     "        guard let address = RelayAddress(text) else { throw Refusal.notAnAddress }\n        self.address = address\n        trust = .system\n", "endpoint"),
    ("E2 the loopback seam takes any host", "PE5", ENDPOINT,
     "        guard RelayEndpoint.isLoopback(address.host) else { throw Refusal.notLoopback }\n", "", "endpoint"),
    ("E3 the loopback seam dials the name it was given", "PE4", ENDPOINT,
     "        // a hosts file that says otherwise.\n        dialHost = \"127.0.0.1\"\n", "        // a hosts file that says otherwise.\n        dialHost = address.host\n", "endpoint"),
    ("E4 loopback is recognised by its beginning", "PE5", ENDPOINT,
     "        LinkText.same(host, \"127.0.0.1\") || LinkText.same(host, \"localhost\")",
     "        host.hasPrefix(\"127.\") || host.hasPrefix(\"localhost\")", "endpoint"),
    ("E5 TLS without host-name verification (seen in the configuration)", "PE6", ENDPOINT,
     "        configuration.certificateVerification = .fullVerification\n", "        configuration.certificateVerification = .noHostnameVerification\n", "endpoint"),
    ("E6 TLS without host-name verification (seen on the wire)", "PL2", ENDPOINT,
     "        configuration.certificateVerification = .fullVerification\n", "        configuration.certificateVerification = .noHostnameVerification\n", "tls"),
    ("E7 TLS without any verification: an unknown authority passes", "PL5", ENDPOINT,
     "        configuration.certificateVerification = .fullVerification\n", "        configuration.certificateVerification = .none\n", "tls"),
    ("E8 TLS without any verification: an expired certificate passes", "PL4", ENDPOINT,
     "        configuration.certificateVerification = .fullVerification\n", "        configuration.certificateVerification = .none\n", "tls"),
    ("E9 no name is verified", "PE8", ENDPOINT, "        return numeric ? nil : address.host\n", "        return nil\n", "endpoint"),
    ("E10 the test seam's TLS dials the address", "PE7", ENDPOINT,
     "        trust = roots.map { .roots($0) } ?? .system\n        dialHost = \"127.0.0.1\"\n",
     "        trust = roots.map { .roots($0) } ?? .system\n        dialHost = address.host\n", "endpoint"),
    ("E11 the switch is on for any value", "PE10", ENDPOINT, "        environment[key] == \"1\"\n", "        environment[key] != nil\n", "endpoint"),
    ("E12 the backoff has no cap", "PE9", LINE,
     "        let raw = overflow ? backoffCap.nanoseconds : min(backoffCap.nanoseconds, product)\n",
     "        let raw = overflow ? backoffCap.nanoseconds : product\n", "endpoint"),
    ("E13 the address parser takes a port above 65535", "PE12", EVENTS, "value >= 1, value <= 65_535 else { return nil }", "value >= 1 else { return nil }", "endpoint"),

    # ---- one connection (RelayLine)
    ("S1 no limit on a frame's size", "PS19", LINE,
     "                        maxFrameSize: RelayWire.maximumFrameBytes, automaticErrorHandling: false\n",
     "                        maxFrameSize: 1 << 24, automaticErrorHandling: false\n", "socket"),
    ("S2 no limit on a message put together from fragments", "PS20", LINE,
     "                                    maxAccumulatedFrameSize: RelayWire.maximumFrameBytes),\n",
     "                                    maxAccumulatedFrameSize: 1 << 24),\n", "socket"),
    ("S3 no reconnection", "PS2", LINE,
     "            guard let self, number == self.attempt, case .waiting = self.state else { return }\n            self.connect()\n",
     "            guard let self, number == self.attempt, case .waiting = self.state else { return }\n            _ = self\n", "socket"),
    ("S4 an unanswered ping ends nothing", "PS15", LINE,
     "            if self.awaitingPong {\n                self.drop(.pingTimeout)\n                return\n            }\n",
     "            if self.awaitingPong {\n                self.awaitingPong = false\n                return\n            }\n", "socket"),
    ("S5 the keep-alive goes on while reading is stopped", "PS21", LINE,
     "            guard self.reading else {\n                self.awaitingPong = false\n                return\n            }\n", "", "socket"),
    ("S6 a socket that takes no bytes is never given up", "PS23", LINE,
     "            guard let self, number == self.attempt else { return }\n            self.drop(.stalled)\n",
     "            guard let self, number == self.attempt else { return }\n            _ = self\n", "socket"),
    ("S7 frames are written to a socket that takes no bytes", "PS22", LINE,
     "        guard case .up(let channel) = state, channel.isWritable else {\n            health.refusedWrites += 1\n",
     "        guard case .up(let channel) = state else {\n            health.refusedWrites += 1\n", "socket"),
    ("S8 no timeout for the upgrade", "PS11", LINE,
     "        upgradeTask = loop.scheduleTask(in: timing.upgradeTimeout) { [weak self] in\n",
     "        upgradeTask = loop.scheduleTask(in: .hours(1)) { [weak self] in\n", "socket"),
    ("S9 a stable connection does not reset the backoff", "PS4", LINE,
     "            guard let self, number == self.attempt else { return }\n            self.health.failuresInARow = 0\n",
     "            guard let self, number == self.attempt else { return }\n            _ = self\n", "socket"),
    ("S10 bytes that follow the answer to the upgrade are dropped", "PS24", LINE,
     "leftOverBytesStrategy: .forwardBytes", "leftOverBytesStrategy: .dropBytes", "socket"),
    ("S11 a stopped line connects again", "PS8", LINE,
     "        state = .stopped\n        attempt += 1\n        cancelTimers()\n", "        cancelTimers()\n", "socket"),
    ("S12 a rate-limited relay is not rested", "PP5", LINE, "            delay = max(delay, timing.restFor)\n", "", "publish"),
    ("S13 reading is not stopped on the socket", "PS21", LINE,
     "        _ = channel.setOption(ChannelOptions.autoRead, value: on)\n        if on { channel.read() }\n",
     "        if on { channel.read() }\n", "socket"),
    ("S14 the fake relay server listens on every interface", "PS25", SERVER,
     "            .bind(host: \"127.0.0.1\", port: port).get()", "            .bind(host: \"0.0.0.0\", port: port).get()", "socket"),

    # ---- publishes (RelaySet)
    ("P1 a publish is made again with the same wrap", "PP3", SET, LAUNCH,
     LAUNCH.replace("guard let wrap = wrapped(ticket.transmission) else {", "guard let wrap = RelaySetStale.wraps[key] ?? wrapped(ticket.transmission) else {")
           .replace("        ticket.wraps += 1\n", "        RelaySetStale.wraps[key] = wrap\n        ticket.wraps += 1\n"), "publish"),
    ("P2 a refused publish is not made again", "PP4", SET,
     "        guard ticket.awaiting.isEmpty else { return }\n        if silent { counters.unanswered += 1 }\n        reschedule(key)\n",
     "        guard ticket.awaiting.isEmpty else { return }\n        if silent { counters.unanswered += 1 }\n", "publish"),
    ("P3 an unanswered publish is not made again", "PP3", SET,
     "        if let key = entry.ticket { released(key, eventID, relay: index, silent: true) }\n", "", "publish"),
    ("P4 a lost connection does not release its publishes", "PP7", SET,
     "            ticket.awaiting[index] = nil\n            tickets[key] = ticket\n            if ticket.awaiting.isEmpty { reschedule(key) }\n",
     "            tickets[key] = ticket\n", "publish"),
    ("P5 a relay's return does not send what waits", "PP2b", SET,
     "        for key in order where tickets[key]?.awaiting.isEmpty == true { attempt(key) }\n", "", "publish"),
    ("P6 the same rumor twice makes two tickets", "PP8", SET, "        if tickets[key] != nil {\n", "        if false {\n", "publish"),
    ("P7 no bound on the publishes that wait", "PP9", SET,
     "        if order.count >= RelaySet.maximumTickets, let oldest = order.first {\n", "        if false, let oldest = order.first {\n", "publish"),
    ("P8 an ephemeral transmission is kept like a stored one", "PP10", SET,
     "        guard transmission.delivery == .durable else {\n", "        guard true else {\n", "publish"),
    ("P9 withdrawing a recipient withdraws everybody's", "PP11", SET,
     "        for key in order where LinkText.same(tickets[key]?.transmission.recipient.hex ?? \"\", recipient.hex) {\n",
     "        for key in order {\n", "publish"),
    ("P10 rate-limited is an ordinary refusal", "PP5", SET, "            if reason == .rateLimited { lines[index].drop(.rateLimited) }\n", "", "publish"),
    ("P11 a relay that answers nothing keeps its connection", "PP14", SET,
     "        if silences[index] >= RelaySet.silentPublishes { lines[index].drop(.silent) }\n", "", "publish"),
    ("P12 a subscription the relay ended is left ended", "PP16", SET,
     "                lines[index].drop(reason == .rateLimited ? .rateLimited : .subscriptionEnded)\n", "                _ = reason\n", "publish"),
    ("P13 an unserved subscription is not noticed", "PP16b", SET,
     "        watchSubscription(index, connections[index], seen: 0)\n", "", "publish"),
    ("P14 reading does not stop for a slow consumer", "PF1", SET,
     "                if inbox.push(.wrap(event, relay: index, live: caughtUp[index]), route: liveRoutes[index]) >= RelaySet.inboxHighWater {\n                    pauseReading()\n                }\n",
     "                inbox.push(.wrap(event, relay: index, live: caughtUp[index]), route: liveRoutes[index])\n", "flow"),  # (S11: the anchor follows `live`; same mutation)
    ("P15 reading never starts again", "PF2", SET,
     "            guard left <= RelaySet.inboxLowWater, let self else { return }\n", "            guard left < 0, let self else { return }\n", "flow"),
    ("P16 deletion requests are not transmitted", "PP17", SET,
     "            for index in lines.indices where lines[index].isWritable { hand(event, to: index, ticket: nil, recipient: nil) }\n",
     "            _ = event\n", "publish"),
    ("P18 a refusal counts as an acceptance", "PP4", SET,
     "        if accepted {\n            // `duplicate:` too: the relay holds the wrap.\n", "        if accepted || !accepted {\n            // `duplicate:` too: the relay holds the wrap.\n", "publish"),
    # (Since the third review two places keep a stopped set from taking a
    # transmission: nothing but the end is applied once the set was
    # ended, and `submit` takes nothing while the set is not running.
    # The break removes both.)
    ("P19 a stopped set keeps publishing", "PP18", SET,
     ("        guard running else {\n            handed?(false)\n            return\n        }\n", TAKE_CLOSED),
     ("", "            return request\n"), "publish"),
    # (The window is checked where a launch is scheduled and where it
    # runs: the break removes both.)
    ("P20 no window: every publish waits for its answer at once", "PF0", SET,
     "        guard !launching, !ready.isEmpty, inFlight < RelaySet.maximumInFlight else { return }\n        launching = true\n"
     "        loop.execute {\n            self.launching = false\n            self.settle()\n"
     "            guard self.running, !self.ready.isEmpty, self.inFlight < RelaySet.maximumInFlight else { return }\n",
     "        guard !launching, !ready.isEmpty else { return }\n        launching = true\n"
     "        loop.execute {\n            self.launching = false\n            self.settle()\n"
     "            guard self.running, !self.ready.isEmpty else { return }\n", "flow"),
    ("P21 a subscription that is still being served is ended after the first interval", "PP16c", SET,
     "            if self.readingPaused || events != seen {\n", "            if self.readingPaused {\n", "publish"),

    # ---- the phone's host (PhoneSimulator)
    ("H1 no session is opened by the host", "PK11", SIM,
     "        guard set != nil, relaysUp > 0, machine.currentPhase == .paired, !machine.mustErase, !machine.isReconciled,\n              !machine.isOpeningSession else { return }\n",
     "        guard false else { return }\n", "link-outages"),
    ("H2 the link is not told that every connection is gone", "PK11", SIM, "            if up == 0, before > 0 { machine.linkDown() }\n", "", "link-outages"),
    # Without this guard the host opens session after session and none is
    # ever reconciled: the group's pairing already fails.
    ("H3 a session is opened although one is being opened", "PK9", SIM,
     "!machine.isReconciled,\n              !machine.isOpeningSession else { return }", "!machine.isReconciled else { return }", "link-outages"),
    ("H4 the link never says that it is opening a session", "PK9", PHONE,
     "    public var isOpeningSession: Bool { challenge != nil }\n", "    public var isOpeningSession: Bool { false }\n", "link-outages"),
    ("H5 no spacing between the sessions the host opens", "PK27", SIM,
     "        if let lastSessionAt, lastSessionAt.adding(seconds: configuration.sessionSpacing) > now { return }\n", "", "link-failures"),
    ("H6 a chat that could not be erased is reported erased", "PK22", SIM, ERASE_FAILED,
     "                    report(.problem(\"a chat could not be erased\"))\n", "link-lifecycle"),
    ("H7 an entry that could not be stored is acknowledged", "PK24", SIM, STORE_FAILED,
     "                    report(.problem(\"an entry could not be stored\"))\n", "link-failures"),
    ("H8 after a failed store the link is not started again", "PK24", SIM, STORE_FAILED,
     "                    report(.problem(\"an entry could not be stored\"))\n                    continue\n", "link-failures"),
    ("H9 a new pairing keeps the earlier pairing's chat", "PK20", SIM,
     "        do {\n            try store.eraseChat(of: offer.assistant.hex)\n        } catch {\n            throw Failure.chat\n        }\n", "", "link-lifecycle"),
    ("H10 a new pairing uses the old key", "PK20", SIM,
     "        let fresh = reservedForTesting ?? LinkSecretKey.generate(entropy: &entropy)\n", "        let fresh = reservedForTesting ?? key\n", "link-lifecycle"),
    ("H11 a wss:// relay is dialled without --live", "PM9", SIM,
     "        guard configuration.allowLive else { throw Failure.liveRelay(address) }\n", "", "sim"),
    # (With two relays the second copy of a wrap would be deleted as a
    # duplicate and hide this: the check with one relay.)
    ("H12 processed wraps are left on the relays", "PK17b", SIM,
     "                if opened.stored { set.requestDeletion(of: [opened.wrapID]) }\n", "", "link-parts"),
    ("H13 a wrap a relay delivers again is not deleted again", "PK7b", SIM,
     "                if wrap.kind == GiftWrap.durableKind { set.requestDeletion(of: [wrap.id]) }\n", "                _ = wrap\n", "link-exchange"),
    ("H14 an unpaired phone keeps its connections", "PK19", SIM,
     "            if set != nil { closeAt = clock.now().adding(seconds: 10) }\n", "            closeAt = nil\n", "link-lifecycle"),
    ("H15 forgetting leaves the phone's waiting publishes", "PK23b", SIM,
     "            set?.cancel(recipient: former)\n            paired = nil\n", "            paired = nil\n", "link-lifecycle"),
    ("H16 a failed save is always reported as a refusal", "PK26b", SIM,
     QUEUED, QUEUED.replace("guard machine.unanswered > before else {", "guard false else {"), "link-failures"),
    ("H17 a paired phone without its key dials anyway", "PM8b", SIM,
     "        if machine.currentPhase == .paired, !hasKey {\n", "        if false {\n", "sim"),

    # ---- corrections after the first review (R1 to R5 and what was found beside them)
    # R5: what a line writes by itself obeys the rule of its text frames.
    ("S15 a pong is queued for every ping, whatever the socket takes (in memory)", "PR2", LINE, PONG_GUARD, "", "frames"),
    ("S16 a pong is queued for every ping, whatever the socket takes (over a socket)", "PS27", LINE, PONG_GUARD, "", "socket-control"),
    ("S17 a pong that was owed is never written", "PR3", LINE,
     "        if context.channel.isWritable, !closing, let payload = owedPong {\n            owedPong = nil\n            pong(context, payload)\n        }\n", "", "frames"),
    ("S18 the line's own ping is written whatever the socket takes", "PR5", LINE,
     "            guard channel.isWritable else {\n                self.health.pingsWithheld += 1\n                return\n            }\n", "", "frames"),
    ("S19 a close frame is answered whatever the socket takes", "PR6", LINE,
     "            guard context.channel.isWritable else {\n                context.close(promise: nil)\n                return\n            }\n", "", "frames"),
    ("S20 pings after a close frame are answered", "PR7", LINE, "        guard !closing else { return }\n", "", "frames"),
    ("S21 no limit on a frame's size (seen from the header alone)", "PS28", LINE,
     "                        maxFrameSize: RelayWire.maximumFrameBytes, automaticErrorHandling: false\n",
     "                        maxFrameSize: 1 << 24, automaticErrorHandling: false\n", "socket-control"),
    # R3: every event a relay was handed has its own bounded life there.
    ("P22 a relay's time to answer ends with the publish (an event another relay accepted is never given up)", "PP19", SET, EXPIRED_GUARD,
     "        guard running, let entry = handed[index][eventID], entry.serial == serial, entry.ticket.map({ self.tickets[$0] != nil }) ?? false else { return }\n",
     "publish-liveness"),
    ("P23 the same, seen when the other relay is lost after 300 publishes", "PP22", SET, EXPIRED_GUARD,
     "        guard running, let entry = handed[index][eventID], entry.serial == serial, entry.ticket.map({ self.tickets[$0] != nil }) ?? false else { return }\n",
     "publish-liveness"),
    ("P24 an event a relay left unanswered is not counted as its silence", "PP21", SET, "        silences[index] += 1\n", "", "publish-liveness"),
    ("P25 an event given up at its deadline stays in the relay's session", "PP19", SET, "        sessions[index].abandon(eventID)\n", "", "publish-liveness"),
    ("P26 ephemeral transmissions have no deadline at a relay", "PP23", SET,
     "                if hand(wrap, to: index, ticket: nil, recipient: transmission.recipient.hex, permission: permission) { taken = true }\n",
     "                perform(sessions[index].publish(wrap), index)\n                taken = true\n", "publish-liveness"),
    ("P27 deletion requests have no deadline at a relay", "PP24", SET,
     "            for index in lines.indices where lines[index].isWritable { hand(event, to: index, ticket: nil, recipient: nil) }\n",
     "            for index in lines.indices where lines[index].isWritable { perform(sessions[index].publish(event), index) }\n", "publish-liveness"),
    ("P28 any frame counts as progress of a subscription", "PP18b", SET,
     "            let events = self.delivered[index]\n", "            let events = self.lines[index].health.framesIn\n", "publish-liveness"),
    # R4: what ended without being accepted is given up at every relay's session.
    ("P29 a withdrawn event stays in the relays' sessions", "PP25", SET,
     "        if sessions[index].abandon(eventID) { counters.withdrawnAtRelays += 1 }\n", "        _ = sessions[index].kept\n", "publish-withdrawal"),
    ("P30 a replaced publish's wrap is not given up", "PP26", SET,
     "            if withdrawn {\n                for (index, wrapID) in ticket.awaiting { withdraw(wrapID, relay: index) }\n            }\n", "", "publish-withdrawal"),
    ("P31 withdrawing a recipient leaves what the relays hold outside a waiting publish", "PP26b", SET, CANCEL_HANDED, "", "publish-withdrawal"),
    ("P32 a wrap given up for lateness is transmitted after authentication", "PP27", SET, "        sessions[index].abandon(eventID)\n", "", "publish-withdrawal"),
    ("H18 the phone's host does not withdraw what waits for a relay's authentication", "PK38", SIM,
     "            set?.cancel(recipient: former)\n            paired = nil\n", "            paired = nil\n", "link-auth"),
    ("H19 the assistant's host does not withdraw what waits for a relay's authentication", "PK39", SUPPORT,
     "            set?.cancel(recipient: key)\n            known[hex] = nil\n", "            known[hex] = nil\n", "link-auth"),
    # R1: an owed erase is done by the host by itself.
    ("H20 an owed erase is not tried by the host by itself", "PK28", SIM, "        reconcile()\n        serviceErasures()\n        drive()\n",
     "        reconcile()\n        drive()\n", "link-cleanup"),
    ("H21 an owed erase waits for a relay (unpaired)", "PK29", SIM, ERASE_GATE,
     "        guard !indeterminate, machine.mustErase, relaysUp > 0 else { return }\n", "link-cleanup"),
    ("H22 an owed erase waits for a relay (paired)", "PK30", SIM, ERASE_GATE,
     "        guard !indeterminate, machine.mustErase, relaysUp > 0 else { return }\n", "link-cleanup"),
    ("H23 an owed erase is tried only while paired", "PK28", SIM, ERASE_GATE,
     "        guard machine.currentPhase == .paired, machine.mustErase else { return }\n", "link-cleanup"),
    ("H24 a failed erase is tried again at every tick, with no schedule", "PK30c", SIM, ERASE_FAILED,
     "                    report(.problem(\"a chat could not be erased\"))\n                    continue\n", "link-cleanup"),
    # R2: the end of a pairing is acted on from the link's state.
    ("H25 the end of a pairing is seen only in the effects of an operation", "PK31", SIM,
     ("        reconcile()\n        var queue = effects\n", "        reconcile()\n        serviceErasures()\n        drive()\n"),
     ("        var queue = effects\n", "        serviceErasures()\n        drive()\n"), "link-forget"),
    ("H26 a pairing that ended without an effect is not withdrawn from the relays", "PK31", SIM,
     "            set?.cancel(recipient: former)\n            paired = nil\n", "            paired = nil\n", "link-forget"),
    ("H27 a forget that failed is said to have succeeded", "PK32", SIM,
     "        default:\n            report(.problem(\"the assistant could not be forgotten\"))\n            return .unchanged\n",
     "        default:\n            return .ended\n", "link-forget"),
    ("H28 the app is not told of a pairing that ended", "PK33", SIM, "            report(.unpaired)\n", "", "link-forget"),
    ("H29 the connections stay open after a pairing ended without an effect", "PK33", SIM,
     "            if set != nil { closeAt = clock.now().adding(seconds: 10) }\n", "", "link-forget"),
    # Beside the findings.
    ("H30 a numbered request queued after a failed save is reported as refused", "PK34", SIM,
     QUEUED, QUEUED.replace("guard machine.unanswered > before else {", "guard false else {"), "link-recovery"),
    ("H31 a link file that could not be read is never read again", "PK35", SIM,
     "        guard !keyRead || machine.currentPhase == .paused else { return }\n", "        guard !keyRead else { return }\n", "link-recovery"),
    ("H32 the same at the start, with an erase owed", "PK36", SIM,
     "        guard !keyRead || machine.currentPhase == .paused else { return }\n", "        guard !keyRead else { return }\n", "link-recovery"),
    ("H33 a device key that could not be read is never read again", "PK37", SIM,
     "        guard !keyRead || machine.currentPhase == .paused else { return }\n", "        guard keyRead, machine.currentPhase == .paused else { return }\n", "link-recovery"),
    ("H34 a device key that cannot be read is taken for no key", "PK37", SIM,
     "        case .unreadable:\n            keyRead = false\n" + KEY_IDLE
     + "            if readFailures == 0 { report(.problem(\"the device key cannot be read\")) }\n            postponeReading()\n            return\n",
     "        case .unreadable:\n            hasKey = false\n", "link-recovery"),

    # ---- corrections after the second review (R6, R7 and their family): a
    # host whose file cannot be read has no transport, and says "not known"
    # R6: the relay set is ended while the pairing is not known.
    ("H35 a phone whose file cannot be read keeps its relay connections", "PK40b", SIM, SUSPEND, "", "link-uncertain"),
    ("H36 the same, seen in the outcome when the file says the pairing stands", "PK41b", SIM, SUSPEND, "", "link-uncertain"),
    ("H37 the same, seen when a relay's authentication ends meanwhile (the pairing ended)", "PK42", SIM, SUSPEND, "", "link-uncertain"),
    ("H38 the same (the pairing stands)", "PK43", SIM, SUSPEND, "", "link-uncertain"),
    ("H39 the set is let go and not ended: it goes on by itself", "PK40b", SIM, "        set.shut()\n        report(.connectivity(up: 0))\n",
     "        report(.connectivity(up: 0))\n", "link-uncertain"),
    # (With no connection open, a set nobody refers to is freed, and its
    # timers with it; a connection that is open keeps its line alive.)
    ("P33 a set told to end at once only closes its queue", "PK42", SET,
     "    func shut() {\n        asksLock.lock()\n        closed = true\n        asksLock.unlock()\n        ask(.end)\n        inbox.finish()\n",
     "    func shut() {\n        inbox.finish()\n", "link-uncertain"),
    ("H40 relays are dialled for whatever the file names, paired or not", "PK60", SIM,
     "        } else if machine.currentPhase == .paired, set == nil {\n", "        } else if set == nil {\n", "link-siblings"),
    ("H41 a pairing found standing after it was not known gets no connections again", "PK41c", SIM,
     "        } else if machine.currentPhase == .paired, set == nil {\n", "        } else if false {\n", "link-uncertain"),
    # R7: refused, taken, or not known yet.
    ("H42 a forget whose save could not be read back is said to have left the pairing as it was", "PK40a", SIM,
     "            report(.problem(\"it is not known yet whether the assistant was forgotten\"))\n            return .undetermined\n",
     "            return .unchanged\n", "link-uncertain"),
    ("H43 what became of a forget is never told", "PK40c", SIM,
     "        if phase == .paused { pending = (.forget, machine.unanswered) }\n", "", "link-uncertain"),
    ("H44 a forget that was not known is always said to have ended the pairing", "PK41c", SIM,
     "            case .forget: taken = machine.currentPhase == .unpaired\n", "            case .forget: taken = true\n", "link-uncertain"),
    ("H45 a request whose save could not be read back is said to be refused", "PK44", SIM, UNDETERMINED, "", "link-outcomes"),
    ("H46 the same for a text", "PK46", SIM, UNDETERMINED, "", "link-outcomes"),
    ("H47 an operation that was not known is always said to have been taken", "PK45", SIM,
     "            case .text, .request: taken = machine.unanswered > pending.unansweredBefore\n",
     "            case .text, .request: taken = true\n", "link-outcomes"),
    ("H48 an operation that was not known is always said not to have been taken", "PK44", SIM,
     "            case .text, .request: taken = machine.unanswered > pending.unansweredBefore\n",
     "            case .text, .request: taken = false\n", "link-outcomes"),
    ("H49 what became of an operation is never told", "PK46", SIM,
     "            report(.determined(pending.operation, taken: taken))\n", "", "link-outcomes"),
    ("H50 while the file cannot be read a further text or request is passed to the link", "PK44b", SIM,
     "        guard !indeterminate else {\n            upkeep()\n            throw Failure.unreadable\n        }\n        let before = machine.unanswered\n",
     "        let before = machine.unanswered\n", "link-outcomes"),
    ("H51 while the file cannot be read a forget is passed to the link", "PK44b", SIM,
     "        guard !indeterminate else {\n            upkeep()\n            return .unreadable\n        }\n", "", "link-outcomes"),
    # The family.
    ("H52 what the link said before its file stopped being readable is still carried out", "PK58", SIM, VOID, "", "link-siblings"),
    ("H53 a wrap that was being worked on when the file stopped being readable is remembered as seen", "PK59", SIM,
     "        guard indeterminate else { return }\n        intake = LinkIntake()\n", "        guard indeterminate else { return }\n", "link-siblings"),
    ("H54 a phone whose file cannot be read keeps reading and deleting what the relays deliver", "PK48", SIM, SUSPEND, "", "link-siblings"),
    ("H55 the same while a pairing waits for its answer", "PK49", SIM, SUSPEND, "", "link-siblings"),
    # (Two places keep an erase from a stale list: the erase driver's gate
    # and the rule that voids effects. The break removes both.)
    ("H56 an erase is tried from memory's list while the file cannot be read", "PK52", SIM, (ERASE_GATE, VOID),
     ("        guard machine.mustErase else { return }\n", ""), "link-siblings"),
    ("H57 a duty the file no longer has leaves its failures counted", "PK51", SIM,
     "        if !machine.mustErase {\n            // (An erase whose record could not be saved, and was.)\n            eraseFailures = 0\n            eraseNotBefore = nil\n        }\n",
     "", "link-siblings"),
    ("H58 a file that stops being readable in the host's own upkeep leaves the relay set to the next step", "PK61", SIM,
     "        drive()\n        // The record of an erase, or the number of the session just\n        // opened, could not be written and read back: the set ends in\n        // this step, not at the next one.\n        suspend()\n",
     "        drive()\n", "link-siblings"),
    ("H62 the same, when the save failed before it changed the file", "PK62", SIM,
     "        drive()\n        // The record of an erase, or the number of the session just\n        // opened, could not be written and read back: the set ends in\n        // this step, not at the next one.\n        suspend()\n",
     "        drive()\n", "link-siblings"),
    ("H63 an app started again over a file it cannot read leaves its relay set running", "PK63", SIM,
     START_RETIRE, "        if ticker == nil {\n", "link-siblings"),
    # The assistant's host (the laboratory's).
    ("H59 the assistant's host goes on from its memory after a save reported a failure", "PK55", SUPPORT,
     "        machine.currentPhase == .ready && stores.disk.failedSaves == failuresSeen\n", "        machine.currentPhase == .ready\n", "link-assistant"),
    ("H60 the assistant's host dials its relays over files that cannot be read", "PK57", SUPPORT,
     "        guard machine.currentPhase == .ready, stores.disk.failedSaves == failures else {\n            dormant = true\n            return\n        }\n",
     "", "link-assistant"),
    ("H61 the assistant's host never recovers its link after a save reported a failure", "PK56", SUPPORT,
     "        if dormant, ticker != nil {\n            revive()\n            return\n        }\n", "", "link-assistant"),
    # What the owner asked comes before what a relay says next.
    ("P34 a withdrawal waits in the loop's queue behind a relay's answer that was read first", "PP28", SET,
     "        // What the owner asked before this frame was read comes first.\n        settle()\n", "", "publish-ordering"),
    ("P35 the end of a set waits in the loop's queue behind a relay's answer that was read first", "PP29", SET,
     "        // What the owner asked before this frame was read comes first.\n        settle()\n", "", "publish-ordering"),
    # The queue of connectivity changes.
    ("S22 every change of connectivity that nobody took is kept", "PR9", SET, COALESCE, "", "frames"),
    ("S23 a run of changes keeps only its last one: a loss of every connection is dropped", "PR10", SET,
     "            if up > 0, wasDown { items.append(Received(event: .connectivity(up: 0), route: nil)) }\n", "", "frames"),
    ("S24 changes are joined across what was delivered between them", "PR11", SET,
     "            while case .connectivity(let earlier)? = items.last?.event {\n                if earlier == 0 { wasDown = true }\n                items.removeLast()\n            }\n",
     "            let wraps = items.filter { if case .wrap = $0.event { return true }; return false }\n            wasDown = items.contains { if case .connectivity(let earlier) = $0.event { return earlier == 0 }; return false }\n            items = wraps\n", "frames"),

    # ---- corrections after the third review. R8: what the owner asked of a
    # relay set and the loop has not taken yet is void at a withdrawal and
    # at the end.
    ("P36 an event is handed to a line although its recipient's withdrawal waits in the list (asked in one step)", "PP30", SET,
     LOOK_WITHDRAWN, "        return true\n", "publish-pending"),
    ("P37 the same, when the withdrawal is asked while the event is being made", "PP36", SET, LOOK_WITHDRAWN, "        return true\n", "publish-pending"),
    ("P38 a withdrawal also voids what is asked after it (the farewell)", "PP31", SET,
     "            case .cancel(let recipient): withdraw(recipient: recipient)\n",
     "            case .cancel(let recipient):\n                withdraw(recipient: recipient)\n                asksLock.lock()\n"
     "                asks.removeAll { if case .transmit = $0 { return true }; return false }\n                asksLock.unlock()\n", "publish-pending"),
    # (Two places keep a publish whose launch was put off from being
    # written after its recipient was withdrawn: the launch applies what
    # the owner asked first, and the last look. The break removes both.)
    ("P39 the launch that was put off does not apply what the owner asked first, and nothing looks before the event is handed over", "PP33", SET,
     (LAUNCH_SETTLE, LAST_LOOK), ("            self.launching = false\n", ""), "publish-pending"),
    # (Since the fourth review a start that was applied after the end
    # would be turned back by the line's own look before it dials; PP35
    # therefore also requires that no line was asked at all, which is
    # what this break changes.)
    ("P40 a set that was ended still applies what waited in its list: a start that was not applied reaches the line", "PP35", SET,
     TAKE_CLOSED, "            return request\n", "publish-pending"),
    ("P41 the same, seen for what is asked of a set after its end", "PP34", SET, TAKE_CLOSED, "            return request\n", "publish-pending"),
    ("P42 an event is handed to a line although the set was ended while it was made", "PP37", SET,
     LOOK_CLOSED, "        guard let recipient else { return true }\n", "publish-pending"),
    ("P43 nothing looks before an event is handed to a line", "PP30", SET, LAST_LOOK, "", "publish-pending"),
    ("P50 an answer that no relay took counts as sent", "PP44", SET,
     "        defer { handed?(taken) }\n", "        defer { handed?(true) }\n", "publish-pending"),
    ("P51 a stored answer that is on its way counts as not taken, and is sent again and again", "PP44", SET,
     "        if taken {\n            tickets[key]?.handed = nil\n", "        if !taken {\n            tickets[key]?.handed = nil\n", "publish-pending"),
    ("P52 a stored answer that was stopped stays, and leaves later beside the next try", "PP44", SET,
     "        } else {\n            retire(key)\n        }\n", "        } else {\n            tickets[key]?.handed = nil\n            handed(false)\n        }\n",
     "publish-pending"),
    # R9: a pairing asked while the device key cannot be read. (Two rules
    # keep it from erasing and replacing: the gate in `pair`, and the
    # unstarted link while the key cannot be read. H64 and H66 remove one
    # each, H65 and H67 both.)
    ("H64 a pairing asked while the key cannot be read is not said to be refused as unreadable", "PK64", SIM, PAIR_GATE, PAIR_UNGATED, "link-entries"),
    ("H65 a pairing is taken while the device key cannot be read (not paired): the chat is erased, the key replaced", "PK64", SIM,
     (PAIR_GATE, KEY_IDLE), (PAIR_UNGATED, ""), "link-entries"),
    ("H66 the link that was in memory stays while the device key cannot be read", "PK66", SIM, KEY_IDLE, "", "link-entries"),
    ("H67 a pairing is taken while the device key cannot be read (a pairing request waited)", "PK65", SIM,
     (PAIR_GATE, KEY_IDLE), (PAIR_UNGATED, ""), "link-entries"),
    # Starting again while a relay set runs.
    ("H68 an app started again keeps the relay set it had (paired)", "PK67", SIM, START_RETIRE, "        if ticker == nil {\n", "link-entries"),
    ("H69 an app started again keeps the relay set it had (a pairing request waited): the request is published", "PK68", SIM,
     START_RETIRE, "        if ticker == nil {\n", "link-entries"),
    # R10: work the assistant's host kept for later.
    ("H70 work kept for later is run as the argument of the guarded call (released when the files are not known)", "PK70", SUPPORT,
     HELD_LOOP, HELD_ARGUMENT, "link-assistant-entries"),
    ("H71 the same, seen inside one release: the second piece runs after the first one's save failed", "PK72", SUPPORT,
     HELD_LOOP, HELD_ARGUMENT, "link-assistant-entries"),
    ("H72 a release looks at the files once, before its first piece", "PK73", SUPPORT, HELD_LOOP, HELD_ONCE, "link-assistant-entries"),
    # R11: the assistant's host started again.
    ("H73 an assistant started again over a file it cannot read keeps the relay set it had", "PK74", SUPPORT, REVIVE_RETIRE, "", "link-assistant-entries"),
    ("H74 an assistant started again over files it can read keeps the relay set it had beside the new one", "PK75", SUPPORT,
     REVIVE_RETIRE, "", "link-assistant-entries"),
    ("H75 an assistant started again keeps the ticker it had beside the new one", "PK75", SUPPORT,
     START_TICKER, "        self.relays = relays\n", "link-assistant-entries"),

    # ---- corrections after the fourth review. R12: what a line does by
    # itself (a new dial, its upgrade request, its own frames) it does
    # only while its set has not been ended. One look, `admitted`, before
    # each of those: the breaks remove it one place at a time.
    ("P44 a line's retry that was due dials after its set was ended from another thread", "PP38", LINE,
     "        guard admitted() else { return }\n        attempt += 1\n", "        attempt += 1\n", "publish-shutdown"),
    ("P49 a dial whose address was being resolved when its set was ended opens its socket", "PP43", LINE,
     "                    guard line.admitted() else { throw SetEnded() }\n", "", "publish-shutdown"),
    ("P45 a set does not tell its lines that it was ended", "PP38", SET,
     "admits: { [weak self] in self?.isOpen ?? false })", "admits: { true })", "publish-shutdown"),
    ("P46 a deadline of the set that was due does not apply what the owner asked first: the relay of an ended set is counted silent", "PP40", SET,
     "    private func expired(_ eventID: String, _ index: Int, _ serial: Int) {\n        settle()\n",
     "    private func expired(_ eventID: String, _ index: Int, _ serial: Int) {\n", "publish-shutdown"),
    ("P47 the watch on a subscription that was due does not apply what the owner asked first: the connection of an ended set is given up as unserved",
     "PP41", SET, "        loop.scheduleTask(in: timing.subscribeTimeout) { [weak self] in\n            self?.settle()\n",
     "        loop.scheduleTask(in: timing.subscribeTimeout) { [weak self] in\n", "publish-shutdown"),
    ("P48 the timer of collected deletion requests that was due does not apply what the owner asked first: a deletion request is made for an ended set",
     "PP42", SET, "    private func flushDeletions() {\n        settle()\n", "    private func flushDeletions() {\n", "publish-shutdown"),
    ("H76 a tick that wakes after the app was stopped reads the file again and dials", "PK76", SIM,
     "    private func tick() {\n        guard !stopped else { return }\n", "    private func tick() {\n", "link-entries"),
    ("S25 the line's own ping is written for a set that was ended", "PR12", LINE,
     "            // The line's own frame: not for a set that was ended.\n            guard self.admitted() else { return }\n", "", "frames"),
    ("S26 a ping is answered for a set that was ended", "PR13", LINE,
     "        guard admitted(context) else { return }\n        var data = context.channel.allocator.buffer(capacity: payload.count)\n",
     "        var data = context.channel.allocator.buffer(capacity: payload.count)\n", "frames"),
    ("S27 a close frame is answered for a set that was ended", "PR14", LINE,
     "            guard admitted(context) else { return }\n            let answer = ", "            let answer = ", "frames"),
    ("S28 a refused frame is named to the relay of a set that was ended", "PR15", LINE,
     "        guard admitted(context) else { return }\n        var data = context.channel.allocator.buffer(capacity: 2)\n",
     "        var data = context.channel.allocator.buffer(capacity: 2)\n", "frames"),
    ("S29 a dial that arrives for a set that was ended sends its upgrade request", "PR16", LINE,
     "        guard line.admitted() else {\n            context.close(promise: nil)\n            return\n        }\n        let address = endpoint.address\n",
     "        let address = endpoint.address\n", "frames"),
    ("S30 a line that finds its set ended does nothing and goes on", "PR12", LINE,
     "        health.unadmitted += 1\n        stop()\n", "        health.unadmitted += 1\n", "frames"),

    # ---- the simulator's files and the tools (PhoneSimCommand)
    ("F1 a file that cannot be read is an absent one", "PM10", COMMAND,
     "        guard let data = try? Data(contentsOf: url) else { return .unreadable }\n",
     "        guard let data = try? Data(contentsOf: url) else { return .absent }\n", "sim"),
    ("F2 the tools run without the switch", "PM1", COMMAND, "        guard PhoneExperiment.forcedOn() else {\n", "        guard true else {\n", "sim"),
    ("F3 the device key is readable by others", "PM7", COMMAND,
     "to: keyFile, mode: 0o600)", "to: keyFile, mode: 0o644)", "sim"),
    ("F4 the chat is not kept across a restart", "PM6", COMMAND,
     "        guard !entries.contains(where: { $0.number == entry.number }) else { return }\n        entries.append(entry)\n",
     "        guard !entries.contains(where: { $0.number == entry.number }) else { return }\n        if entries.isEmpty { return }\n        entries.append(entry)\n", "sim"),
    # 0.2.73: PS5 judges the live line's waits by failure count. A line whose
    # backoff never grows, or is never capped, must still fail PS5 itself
    # (E12 covers the cap through the unit check PE9).
    ("S31 the line's backoff never grows (every wait one base step)", "PS5", LINE,
     "        let doublings = min(max(failures, 1) - 1, 40)\n",
     "        let doublings = 0\n", "socket"),
    ("S32 the line's backoff has no cap (PS5 on the live line)", "PS5", LINE,
     "        let raw = overflow ? backoffCap.nanoseconds : min(backoffCap.nanoseconds, product)\n",
     "        let raw = overflow ? backoffCap.nanoseconds : product\n", "socket"),
]

# Text appended to a file for one break (a declaration its new text needs).
EXTRA = {
    "P1": (SET, "\nenum RelaySetStale { nonisolated(unsafe) static var wraps: [String: NostrEvent] = [:] }\n"),
}

MAIN = """import ArgumentParser

@main
struct PhoneTransportCheck: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "phone-transport-check",
        subcommands: [PhoneTransportSelftest.self, PhoneSimCommand.self, PhoneRelayCommand.self])
}
"""

# Stands in for parts of the CLI in the scratch package only.
SHIM = """import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// RelayEndpoint reads the phone switch through the settings store; the
/// scratch package has none (nothing saved: the default).
enum KeychainHelper {
    static let phoneAppEnabledKey = "ada.phoneApp.enabled"
    static func load(key: String) -> String? { nil }
    static func loadIgnoringCapture(key: String) -> String? { nil }
}

/// The CLI's own two also look at the assistants' files, which can be busy.
/// Here there are none: a look is always an answer.
struct PhonePermission: Sendable {
    let handoff: @Sendable (() -> Void) -> Bool

    init(check: @escaping @Sendable () -> Bool) {
        handoff = { commit in
            guard check() else { return false }
            commit()
            return true
        }
    }

    func allows() -> Bool { handoff({}) }
}

final class PhoneRequestValidity: @unchecked Sendable {
    private let lock = NSLock()
    private var revoked = false

    func revoke() { lock.withLock { revoked = true } }
    var isValid: Bool { lock.withLock { !revoked } }
}

enum PrivateStorage {
    struct Failed: Error {}

    @discardableResult
    static func writeAtomicallyPhased(_ data: Data, to url: URL, mode explicitMode: mode_t? = nil) throws -> String {
        let scratch = url.deletingLastPathComponent().appendingPathComponent(".tmp-" + UUID().uuidString)
        let fd = open(scratch.path, O_WRONLY | O_CREAT | O_EXCL, explicitMode ?? 0o600)
        guard fd >= 0 else { throw Failed() }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        // As the real one: exactly this mode, whatever the umask took off at `open`.
        let exact = fchmod(fd, explicitMode ?? 0o600) == 0
        fsync(fd)
        close(fd)
        guard written == data.count, exact, rename(scratch.path, url.path) == 0 else {
            unlink(scratch.path)
            throw Failed()
        }
        try fsyncDirectory(url.deletingLastPathComponent().path)
        return url.path
    }

    static func ensureDirectory(_ url: URL, mode: mode_t = 0o700) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: Int(mode)])
    }

    static func fsyncDirectory(_ path: String) throws {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw Failed() }
        fsync(fd)
        close(fd)
    }
}
"""

MANIFEST = """// swift-tools-version:6.0
import PackageDescription
let package = Package(
    name: "phone-transport-break",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "%(checkouts)s/swift-secp256k1"),
        .package(path: "%(checkouts)s/swift-argument-parser"),
        .package(path: "%(checkouts)s/swift-nio"),
        .package(path: "%(checkouts)s/swift-nio-ssl"),
        .package(path: "%(checkouts)s/swift-atomics"),
        .package(path: "%(checkouts)s/swift-collections"),
        .package(path: "%(checkouts)s/swift-system"),%(crypto_dependency)s
    ],
    targets: [
        .target(
            name: "BrigliaLink",
            dependencies: [.product(name: "P256K", package: "swift-secp256k1"),%(crypto_product)s],
            path: "BrigliaLink/Sources/BrigliaLink"
        ),
        .executableTarget(
            name: "phone-transport-check",
            dependencies: [
                "BrigliaLink", .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "NIOCore", package: "swift-nio"), .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"), .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),%(crypto_product)s
            ],
            path: "TelegramConcierge",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
"""

SWIFTPM_FLAGS = []


def run(cmd, cwd, timeout=3600):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout)


def build(tree):
    extra = ["--build-system", "native"] if sys.platform == "darwin" else ["-j", "2"]
    r = run(["swift", "build", "--product", "phone-transport-check"] + extra + SWIFTPM_FLAGS, tree)
    if r.returncode != 0:
        errors = [line for line in (r.stdout + r.stderr).splitlines() if "error:" in line]
        raise RuntimeError("build failed:\n" + ("\n".join(errors[:12]) or (r.stdout + r.stderr)[-2500:]))
    return tree / ".build" / "debug" / "phone-transport-check"


def selftest(binary, tree, group, stop_after=None):
    # A break waits for one named check: the run ends as soon as it fails.
    extra = ["--stop-after", stop_after] if stop_after else []
    return run([str(binary), "__phone-transport-selftest", "--only", group] + extra, tree, timeout=900)


def pairs(old, new):
    """The replacements of one break: one, or several in the same file."""
    if isinstance(old, tuple):
        assert isinstance(new, tuple) and len(old) == len(new), "a break's old and new tuples differ in length"
        return list(zip(old, new))
    return [(old, new)]


def mutate(tree, rel, old, new, label):
    path = tree / rel
    text = path.read_text(encoding="utf-8")
    changed = text
    for one, other in pairs(old, new):
        if changed.count(one) != 1:
            raise RuntimeError(f"break anchor moved: {rel}: {one[:80]!r} (found {changed.count(one)})")
        changed = changed.replace(one, other)
    extra = EXTRA.get(label.split()[0])
    if extra and extra[0] == rel:
        changed += extra[1]
    path.write_text(changed, encoding="utf-8")
    return text


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--check-anchors", action="store_true")
    ap.add_argument("--matcher-selftest", action="store_true")
    ap.add_argument("--keep")
    ap.add_argument("--swiftpm-flag", action="append", default=[])
    args = ap.parse_args()
    if args.matcher_selftest:
        return break_matcher.run_matcher_selftest()
    SWIFTPM_FLAGS.extend(args.swiftpm_flag)
    labels = [b[0].split()[0] for b in BREAKS]
    assert len(labels) == len(set(labels)), "duplicate break labels"
    if args.check_anchors:
        bad = 0
        for label, _, rel, old, new, _ in BREAKS:
            text = (ROOT / rel).read_text(encoding="utf-8")
            for one, other in pairs(old, new):
                n = text.count(one)
                if n != 1 or one == other:
                    bad += 1
                    print(f"✖ {label}: anchor found {n} time(s)" + (" (no-op)" if one == other else ""))
                    break
        print(f"{len(BREAKS) - bad}/{len(BREAKS)} anchors unique")
        return 1 if bad else 0
    checkouts = ROOT / ".build" / "checkouts"
    linux = sys.platform != "darwin"
    needed = ["swift-secp256k1", "swift-argument-parser", "swift-nio", "swift-nio-ssl", "swift-atomics", "swift-collections",
              "swift-system"] + (["swift-crypto"] if linux else [])
    for name in needed:
        if not (checkouts / name).is_dir():
            print(f"✖ {checkouts / name} is missing: build the repository once first")
            return 1
    work = Path(args.keep) if args.keep else Path(tempfile.mkdtemp(prefix="briglia-phonetransportbreak-"))
    tree = work / "tree"
    if tree.exists():
        shutil.rmtree(tree)
    tree.mkdir(parents=True)
    shutil.copytree(ROOT / "BrigliaLink", tree / "BrigliaLink")
    for rel in TRANSPORT + HOST:
        (tree / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / rel, tree / rel)
    (tree / "TelegramConcierge" / "Root.swift").write_text(MAIN)
    (tree / "TelegramConcierge" / "PrivateStorageStandIn.swift").write_text(SHIM)
    (tree / "Package.swift").write_text(MANIFEST % {
        "checkouts": str(checkouts),
        "crypto_dependency": f'\n        .package(path: "{checkouts}/swift-crypto"),' if linux else "",
        "crypto_product": ' .product(name: "Crypto", package: "swift-crypto"),' if linux else "",
    })
    failures = executed = 0
    kinds = {}
    preconditions = break_matcher.precondition_lines(ROOT, ["TelegramConcierge/CLI/PhoneTransportSelftest*.swift"])
    try:
        binary = build(tree)
        groups = sorted({b[5] for b in BREAKS})
        total = 0
        for group in groups:
            r = selftest(binary, tree, group)
            ok = r.returncode == 0 and "✖" not in r.stdout
            total += sum(1 for line in r.stdout.splitlines() if line.startswith("✔"))
            print(("✔" if ok else "✖") + f" positive control: the unmodified copy passes --only {group}", flush=True)
            if not ok:
                print((r.stdout + r.stderr)[-3000:])
                return 1
        print(f"  ({total} checks in the groups used)", flush=True)
        for label, check, rel, old, new, group in BREAKS:
            if args.only and label.split()[0] not in args.only.split(","):
                continue
            executed += 1
            try:
                original = mutate(tree, rel, old, new, label)
            except RuntimeError as e:
                failures += 1
                print(f"✖ {label}: {e}", flush=True)
                continue
            try:
                binary = build(tree)
                verdict = None
                out = ""
                for attempt in (1, 2):
                    try:
                        r = selftest(binary, tree, group, check)
                    except subprocess.TimeoutExpired:
                        verdict = "hung"
                        break
                    out = r.stdout + r.stderr
                    verdict = break_matcher.judge(out, r.returncode, check, preconditions)
                    if verdict != "inconclusive":
                        break
                    print(f"  … {label}: inconclusive (a setup guard failed), attempt {attempt}", flush=True)
                if verdict == "hung":
                    failures += 1
                    print(f"✖ {label}: the selftest hung (timeout)", flush=True)
                    continue
                kinds[verdict] = kinds.get(verdict, 0) + 1
                if verdict in ("assertion", "precondition"):
                    print(f"✔ caught: {label}  [{check}]" + ("  (on a precondition line)" if verdict == "precondition" else ""), flush=True)
                else:
                    failures += 1
                    failed = [line[:12] for line in out.splitlines() if line.startswith("✖")]
                    why = "INCONCLUSIVE twice: a setup guard failed" if verdict == "inconclusive" else "NOT caught"
                    print(f"✖ {why}: {label}  [{check}] (exit {r.returncode}; failed: {failed[:8]})", flush=True)
                    if args.verbose:
                        print(out[-2500:])
            except RuntimeError as e:
                failures += 1
                print(f"✖ {label}: {str(e)[:1500]}", flush=True)
            finally:
                (tree / rel).write_text(original, encoding="utf-8")
        break_matcher.report(executed, failures, kinds)
        return 1 if failures else 0
    finally:
        if not args.keep:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    import os
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
