#!/usr/bin/env python3
"""Deliberate breaks for the phone channel inside the assistant (stages S5a, S5b, S6, S7 and S8).

Method (as scripts/inbound_adapter_break_test.py): copy the tree to a
scratch directory, build the real binary once (positive control: every
group used passes), then apply one mutation at a time, rebuild
incrementally, run `__phone-channel-selftest --only <group> --stop-after
<check>` and require the NAMED check to be reported failed (a line starting
with the mark and the check's code), not merely a non-zero exit. A mutation
that does not compile, or whose anchor is not found exactly once, counts as
a failure of this script. The repository is never modified; the selftest
runs offline, on the loopback interface, with temporary XDG roots.

Usage: python3 scripts/phone_channel_break_test.py [--keep-build DIR] [--only H1,M2] [--check-anchors] [--verbose]
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LINUX_JOBS = ["-j", "2"] if sys.platform.startswith("linux") else []
S = "TelegramConcierge/Services/"
SERVICE = S + "PhoneLink/PhoneLinkService.swift"
PHONE = S + "ConversationManager+Phone.swift"
STOP = S + "ConversationManager+Stop.swift"
MIDTURN = S + "ConversationManager+MidTurn.swift"
PERSISTENCE = S + "ConversationManager+Persistence.swift"
INBOUND = S + "ConversationManager+Inbound.swift"
CHANNELS = S + "ConversationManager+Channels.swift"
STORE = S + "PhoneLink/PhoneLinkStore.swift"
CONTROL = S + "ConversationManager+ControlCommands.swift"
UPDATE = S + "ConversationManager+UpdateNotice.swift"
SETTINGS = S + "ConversationManager+SettingsWriter.swift"
PAIRING = S + "ConversationManager+PhonePairing.swift"
QR = "TelegramConcierge/Utilities/QRCode.swift"
MENUPHONE = "TelegramConcierge/CLI/Menu/MenuPhone.swift"
MENUWORKFLOW = "TelegramConcierge/CLI/Menu/MenuWorkflow.swift"
CATALOG = "TelegramConcierge/Utilities/CredentialCatalog.swift"
PHONECOMMAND = "TelegramConcierge/CLI/PhoneCommand.swift"
LIFE = S + "ConversationManager+PhoneLifecycle.swift"
BARRIER = S + "ConversationManager+UpgradeBarrier.swift"
MODEL = S + "ConversationManager+ModelCommands.swift"
MINDEXPORT = S + "MindExportService.swift"
SERVICEUNIT = "TelegramConcierge/CLI/ServiceCommand.swift"
UPGRADESERVICE = "TelegramConcierge/CLI/UpgradeService.swift"
PROFILES = "TelegramConcierge/CLI/ProfilesCommand.swift"
REQUESTS = S + "ConversationManager+PhoneRequests.swift"
SNAPSHOT = S + "PhoneStateSnapshot.swift"
ROUTES = "TelegramConcierge/CLI/Menu/PhoneRoutes.swift"
SIWCFLOW = S + "SIWC/SIWCFlow.swift"
MENUWORKFLOWSIWC = "TelegramConcierge/CLI/Menu/MenuWorkflow+SIWC.swift"
SETTINGSWRITER = S + "Settings/SettingsWriter.swift"
MULTI = S + "ConversationManager+MultiAssistant.swift"
COMMAND = "__phone-channel-selftest"

ENTRY = "        guard started else { return .refused(.stopped) }\n        guard usable(), var link = machine else { return .refused(.filesNotKnown) }\n"
BARE = "        guard usable(), var link = machine else { return .refused(.filesNotKnown) }\n"

# (label, the check that must fail, file, old, new, group)
BREAKS = [
    # ---- admission: stop() is a barrier
    ("H1 a send after stop() is not said as stopped", "CS1", SERVICE,
     ENTRY + "        let before = counters(link)\n", BARE + "        let before = counters(link)\n", "host-stop"),
    ("H2 an unpairing after stop() is not said as stopped", "CS1", SERVICE,
     ENTRY + "        do {\n            let effects = try link.unpair", BARE + "        do {\n            let effects = try link.unpair", "host-stop"),
    ("H3 a wipe after stop() is not said as stopped", "CS1", SERVICE,
     "    func wipe() -> PhoneLinkOutcome {\n        guard started else { return .refused(.stopped) }\n", "    func wipe() -> PhoneLinkOutcome {\n", "host-stop"),
    ("H4 a tick after stop() recovers the link", "CS2", SERVICE,
     "        ticks += 1\n        guard started else { return }\n", "        ticks += 1\n", "host-stop"),
    ("H5 stop() does not mark the instance stopped", "CS2", SERVICE,
     "    func stop() async {\n        started = false\n", "    func stop() async {\n", "host-stop"),
    ("H6 the channel throws for a refusal no later try can change", "CS1", SERVICE,
     "        } catch {\n            refusedSends += 1\n        }\n", "        } catch {\n            refusedSends += 1\n            throw error\n        }\n", "host-stop"),
    ("H38 a pairing offer after stop() is not said as stopped", "CS1", SERVICE,
     "        guard started else { return .failure(.stopped) }\n        guard relays.allSatisfy", "        guard relays.allSatisfy", "host-stop"),
    ("H39 stop() does not end the relay set in its own step", "CS2", SERVICE,
     "        let pump = self.pump\n        retire()\n        await ending?.stop()\n", "        let pump = self.pump\n        await ending?.stop()\n", "host-stop"),
    ("H7 a start while running keeps the former relay set", "CS4", SERVICE,
     "    private func revive() -> AssistantLink? {\n        retire()\n", "    private func revive() -> AssistantLink? {\n", "host-stop"),
    ("H8 a start while running keeps the former ticker", "CS4", SERVICE,
     "        started = true\n        ticker?.cancel()\n", "        started = true\n", "host-stop"),
    # ---- acknowledgement after durability, the drain
    ("H9 the receipt is settled before the carrier is saved", "CX3", SERVICE,
     "            let saved = await carriers.savePhoneCarrierReportingFirst(id: carrierID, text: text)\n",
     "            let saved = (outcome: CarrierOutcome.saved(.message), first: false)\n            Task { _ = await carriers.savePhoneCarrier(id: carrierID, text: text) }\n", "host-exchange"),
    ("H10 the channel takes another chat id", "CX6", SERVICE,
     "            guard chatId == Self.chatId else { throw PhoneLinkRefusal.address }\n", "", "host-exchange"),
    ("H11 a link with no key says it has receipts to ask about", "CX1", SERVICE,
     "    var hasReceipts: Bool { started && pause != .noKey }\n", "    var hasReceipts: Bool { started }\n", "host-exchange"),
    ("H12 a request that changes something is answered as done instead of refused as unsupported", "CX8", SERVICE,
     "            case .mutation?, .secretMutation?:\n", "            case .mutation?, .secretMutation?:\n                if !item.receipts.isEmpty { return link.finishEffect(item, outcome: .result(ok: true, code: \"done\"), now: clock.now(), entropy: &entropy) }\n", "host-exchange"),
    # ---- lazy start, what cannot be read
    ("H13 relays are dialled with nothing paired", "CL1", SERVICE,
     "        guard hasSomethingToHear(link) else { return }\n        let endpoints", "        let endpoints", "host-lazy"),
    ("H14 a key that cannot be read is no key", "CL3", SERVICE,
     "        case .unreadable:\n            pause = .keyUnreadable\n", "        case .unreadable:\n            pause = .noKey\n", "host-lazy"),
    ("H15 relay addresses that cannot be read are no relays", "CL5", SERVICE,
     "        case .unreadable: return nil\n        case .value(let list): return list\n", "        case .unreadable: return []\n        case .value(let list): return list\n", "host-lazy"),
    ("H16 the gate is clear while the files are not known", "CL3", SERVICE,
     "        guard usable(), let link = machine else { return .unknown }\n", "        guard usable(), let link = machine else { return .clear }\n", "host-lazy"),
    # ---- three outcomes
    ("H17 a failed send is refused whatever the file says", "CF2", SERVICE,
     "            return wasWritten(since: before, in: recovered) ? .taken : .refused(.storage)\n", "            return .refused(.storage)\n", "host-failures"),
    ("H18 a send that is not known is said as refused", "CF3", SERVICE,
     "                undetermined = (text, role, only, before, scope, typedOn)\n                return .unknown\n", "                return .refused(.storage)\n", "host-failures"),
    ("H19 a send while the files are not known reaches the link", "CF4", SERVICE,
     BARE + "        let before = counters(link)\n", "        guard var link = machine else { return .refused(.filesNotKnown) }\n        let before = counters(link)\n", "host-failures"),
    ("H20 an unknown send is posted again although it was written", "CF5", SERVICE,
     "        if !wasWritten(since: pending.counters, in: link) {\n            held.insert(", "        if lostSends >= 0 {\n            held.insert(", "host-failures"),
    ("H21 an unknown send that was not written is dropped", "CF7", SERVICE,
     "        if !wasWritten(since: pending.counters, in: link) {\n            held.insert(", "        if lostSends < 0 {\n            held.insert(", "host-failures"),
    ("H36 a send refused while the files are not known is dropped", "CB10", SERVICE,
     "        case .refused(.filesNotKnown), .refused(.storage):\n            keep(Kept(text: text, role: role, only: only, scope: scope))\n        case .refused(let why):",
     "        case .refused(.filesNotKnown), .refused(.storage):\n            recoverSoon = true\n        case .refused(let why):", "host-kept"),
    ("H37 what the host kept is never posted", "CF5", SERVICE,
     "        while usable(), !held.isEmpty, let link = machine {\n", "        while usable(), !held.isEmpty, lostSends < 0, let link = machine {\n", "host-failures"),
    ("H22 a failed save in a call does not end the transport", "CF8", SERVICE,
     "        epoch += 1\n        intake = LinkIntake()\n        retire()\n    }\n", "        epoch += 1\n        intake = LinkIntake()\n    }\n", "host-failures"),
    ("H23 a failed unpairing is refused whatever the file says", "CF11", SERVICE,
     "            return recovered.devices.contains { LinkText.same($0.key.hex, device.hex) } ? .refused(.storage) : .taken\n",
     "            return .refused(.storage)\n", "host-failures"),
    ("H24 the link's own refusal of an unpairing is taken for a failed save", "CF12", SERVICE,
     "            let effects = try link.unpair(device, erase: erase, now: clock.now())\n            machine = link\n            run(effects)\n            return .taken\n        } catch {\n            machine = link\n            guard disk.failedSaves != failuresSeen else { return .refused(.link(error as? LinkFailure ?? .notReady)) }\n",
     "            let effects = try link.unpair(device, erase: erase, now: clock.now())\n            machine = link\n            run(effects)\n            return .taken\n        } catch {\n            machine = link\n", "host-failures"),
    ("H25 a failed wipe is taken whatever the file says", "CF15", SERVICE,
     "            return recovered.wipeGeneration > before ? .taken : .refused(.storage)\n", "            return .taken\n", "host-failures"),
    ("H26 what waited for a removed phone is still published", "CF16", SERVICE,
     "            set?.cancel(recipient: key)\n            known[hex] = nil\n", "            known[hex] = nil\n", "host-failures"),
    # ---- recovery, resumption, work that waits
    ("H27 the recovery asks for no carrier", "CR2", SERVICE,
     "        let results = lookups.map { ($0.receipt, carriers?.lookupPhoneCarrier(id: $0.carrierID) ?? LookupResult.unreadable) }\n",
     "        let results: [(ReceiptKey, LookupResult)] = lookups.isEmpty ? [] : []\n", "host-resume"),
    ("H28 the core's outcome is given to whatever link is there", "CR1", SERVICE,
     "            guard started, mine == epoch, usable(), var link = machine else {\n", "            guard started, usable(), var link = machine else {\n", "host-resume"),
    ("H29 a resumption into another link asks for no recovery", "CR1", SERVICE,
     "            guard started, mine == epoch, usable(), var link = machine else {\n                recoverSoon = true\n",
     "            guard started, mine == epoch, usable(), var link = machine else {\n", "host-resume"),
    ("H30 a recovery keeps what waited for the core", "CR3", SERVICE,
     "        recoverSoon = false\n        waiting = []\n", "        recoverSoon = false\n", "host-resume"),
    ("H31 a removed phone's waiting text is given to the core", "CR5", SERVICE,
     "            waiting.removeAll { LinkText.same($0.device.hex, hex) }\n", "", "host-resume"),
    ("H32 a sign-in address becomes a message", "CI1", SERVICE,
     "            if carriers.isPhoneSignInAddress(text) {\n", "            if false, carriers.isPhoneSignInAddress(text) {\n", "host-resume"),
    ("H33 an effect runs although its begin was not saved", "CI2", SERVICE,
     "            machine = link\n            suspendIfUnknown()\n            return\n        }\n        guard usable() else { return }\n        handing = true\n        let reply = await carriers.takePhoneSignIn(text)\n",
     "            machine = link\n            suspendIfUnknown()\n        }\n        handing = true\n        let reply = await carriers.takePhoneSignIn(text)\n", "host-resume"),
    ("H34 an effect is not recorded as begun before it runs", "CI3", SERVICE,
     "            try link.beginEffect(item)\n            machine = link\n", "            if lostSends < 0 { try link.beginEffect(item) }\n            machine = link\n", "host-resume"),
    ("H35 an effect that returns into another link posts its reply", "CI4", SERVICE,
     "        guard started, mine == epoch, usable(), var after = machine else {\n            recoverSoon = true\n            return\n        }\n",
     "        guard started, usable(), var after = machine else {\n            recoverSoon = true\n            return\n        }\n", "host-resume"),
    # ---- what a retired set delivers; what the host kept, at a stop
    ("H51 what a retired relay set still delivers is handled", "CD1", SERVICE,
     "        guard let set, set === source else {\n            retiredDeliveries += 1\n            return\n        }\n", "        guard let set else { return }\n", "host-retired"),
    ("H40 the sends the host kept outlive stop()", "CD2", SERVICE,
     "        lostSends += held.count\n        held = []\n        // (Whether this one was written is what the file says.)\n", "        // (Whether this one was written is what the file says.)\n", "host-retired"),
    ("H50 the send whose outcome was not known outlives stop()", "CD2", SERVICE,
     "        // (Whether this one was written is what the file says.)\n        undetermined = nil\n", "", "host-retired"),
    ("H41 a tick after a stop in the middle of a flush recovers the link", "CD3", SERVICE,
     "        ticks += 1\n        guard started else { return }\n", "        ticks += 1\n", "host-retired"),
    # ---- the pairing offer
    ("H42 a first offer makes a key without reading the key store again", "CK2", SERVICE,
     "            switch keys.load() {\n            case .unreadable:\n                return .failure(.filesNotKnown)\n",
     "            switch PhoneLinkStored<LinkSecretKey>.absent {\n            case .unreadable:\n                return .failure(.filesNotKnown)\n", "host-offer"),
    ("H43 other relay addresses are taken while a phone is paired", "CK5", SERVICE,
     "            guard before.devices.isEmpty else { return .failure(.relays) }\n", "", "host-offer"),
    ("H44 the name is tried only after the key was saved", "CK1", SERVICE,
     "            secret: [UInt8](repeating: 0, count: PairingOffer.secretBytes), name: name,\n",
     "            secret: [UInt8](repeating: 0, count: PairingOffer.secretBytes), name: \"\",\n", "host-offer"),
    ("H45 an address this build does not dial is not refused as such", "CK1", SERVICE,
     "        guard relays.allSatisfy({ configuration.endpoint($0) != nil }) else { return .failure(.relays) }\n", "", "host-offer"),
    # ---- between two effects; a wipe while the core holds a text; a file that cannot be read
    ("H46 the files are not looked at between two effects of one call", "CV1", SERVICE,
     "        while !queue.isEmpty {\n            suspendIfUnknown()\n            guard pause == nil else { return }\n", "        while !queue.isEmpty {\n", "host-effects"),
    ("H47 a wipe goes on while the host's drain is inside the core", "CV2", SERVICE,
     "        guard !draining, waiting.isEmpty else { return .refused(.link(.busy)) }\n", "", "host-effects"),
    ("H49 a link file that cannot be read is an absent one", "CY1", STORE,
     "        case .value(let bytes): return .bytes(bytes)\n        case .unreadable: return .unreadable\n",
     "        case .value(let bytes): return .bytes(bytes)\n        case .unreadable: return .absent\n", "host-files"),
    # ---- the manager: the carrier, the lookup
    ("M1 a phone's text is accepted without a saved carrier", "CE2", PHONE,
     "InboundItem(message: message, requireSavedCarrier: true)", "InboundItem(message: message, requireSavedCarrier: false)", "manager-exchange"),
    ("M2 the message's id is not the carrier's", "CE6", PHONE,
     "        let message = Message(id: carrier, role: .user, content: text, timestamp: stamp, originChannel: PhoneLinkService.address)\n",
     "        let message = Message(role: .user, content: text, timestamp: stamp, originChannel: PhoneLinkService.address)\n", "manager-exchange"),
    ("M3 no link is made at launch although a key exists", "CE4", PHONE,
     "        if case .absent = PhoneLinkKeyStore.secretStore.load() { return }\n        ensurePhoneLink()\n",
     "        if case .absent = PhoneLinkKeyStore.secretStore.load() { return }\n", "manager-exchange"),
    ("M4 a link is made at launch with no key", "CM1", PHONE,
     "        if case .absent = PhoneLinkKeyStore.secretStore.load() { return }\n", "", "manager-inbound"),
    ("M5 the phone's channel is not registered", "CM3", PHONE,
     "        channels[.phone] = service\n", "", "manager-inbound"),
    ("M6 a copy only the history file holds is absent", "CT3", PHONE,
     "        if history.contains(carrier) { return .unreadable }\n", "", "manager-stores"),
    ("M7 a copy only the queue file holds is found, whoever wrote the queue", "CT4", PHONE,
     "        if queue.contains(carrier) { return midTurnQueueFileLeadsMemory ? .found(.queued) : .unreadable }\n",
     "        if queue.contains(carrier) { return .found(.queued) }\n", "manager-stores"),
    ("M8 a history file that cannot be read is an empty one", "CT5", PHONE,
     "              let history = Self.storedMessageIds(at: conversationFileURL),\n",
     "              let history = Optional(Self.storedMessageIds(at: conversationFileURL) ?? []),\n", "manager-stores"),
    ("M9 the queue file is never ahead of memory", "CT6", PHONE,
     "        if queue.contains(carrier) { return midTurnQueueFileLeadsMemory ? .found(.queued) : .unreadable }\n",
     "        if queue.contains(carrier) { return .unreadable }\n", "manager-stores"),
    ("M10 a write of the queue does not end the file's lead", "CT4", MIDTURN,
     "        // file will hold (see `lookupPhoneCarrier`).\n        midTurnQueueFileLeadsMemory = false\n", "        // file will hold (see `lookupPhoneCarrier`).\n", "manager-stores"),
    # ---- the manager: the removal gate, the marker
    ("M11 the removal sites do not ask the gate", "CG3", STOP,
     "        if let why = phoneCarrierRemovalRefusal(of: removed) { throw PruneArchiveStore.Failure(why) }\n", "", "manager-gate"),
    ("M12 a carrier the gate names may leave", "CG3", PHONE,
     "            guard carriers.contains(where: { held.contains($0.id.uuidString) }) else { return nil }\n            return \"a message from the phone app has not been confirmed to it yet and stays in history until it is\"\n",
     "            _ = held\n            return nil\n", "manager-gate"),
    ("M13 files that are not known let a phone's message leave", "CG6", PHONE,
     "            return \"the phone link's files are not known right now; messages from the phone app stay in history until they are\"\n",
     "            return nil\n", "manager-gate"),
    # (M14, "a wipe goes on while a receipt is unsettled", ended with stage S7: the wipe raises the
    # generation and goes on by design. Its inverse is N3.)
    ("M15 a Mind import goes on while a receipt is unsettled", "CG4", PERSISTENCE,
     "        if phoneReplacementRefusal() != nil { return .refusedGate }\n", "", "manager-gate"),
    ("M16 a replacement asks only what memory holds", "CG4", PHONE,
     "        case .blocked:\n            return \"a message from the phone app has not been confirmed to it yet\"\n",
     "        case .blocked:\n            return nil\n", "manager-gate"),
    # (S7 correction round 4: a phone's message whose turn's record cannot be written is refused before any
    # turn starts, so CG8 now exercises the refusal in the inbound core, not the branch in startActiveProcessing.)
    ("M17 a phone message's refused record sets Telegram's flag instead of the link's count", "CG8", INBOUND,
     "            if commit == .refused {\n                phoneLink?.noteMarkerFailure()\n",
     "            if commit == .refused {\n                inboundDurabilityFailure = true\n", "manager-gate"),
    ("M18 the phone's intake has no guard during a memory replacement", "CG9", PHONE,
     "        guard !admissionPaused, !isRestoringMind else { return (.uncertain, false) }\n", "", "manager-gate"),
    ("M23 the phone's intake has no guard during an update pause", "CG9", PHONE,
     "        guard !admissionPaused, !isRestoringMind else { return (.uncertain, false) }\n", "        guard !isRestoringMind else { return (.uncertain, false) }\n", "manager-gate"),
    ("M19 a lookup reads the stores while they are being replaced", "CT7", PHONE,
     "        guard !isRestoringMind else { return .unreadable }\n", "", "manager-stores"),
    ("M21 a send the host refuses for good is thrown to the manager, which parks it", "CE7", SERVICE,
     "        } catch {\n            refusedSends += 1\n        }\n", "        } catch {\n            refusedSends += 1\n            throw error\n        }\n", "manager-exchange"),
    ("M22 a link is made with no key, over whatever files are there", "CG10", PHONE,
     "        if case .absent = PhoneLinkKeyStore.secretStore.load() { return }\n", "", "manager-gate"),
    # ---- the switch
    ("M20 a saved latest channel of the phone's kind is adopted", "CO5", CHANNELS,
     "        guard address.kind != .phone || PhoneExperiment.isEnabled() else { return }\n", "", "off"),
    ("O1 a phone link is made without the switch (both guards)", "CO1", PHONE,
     ("        guard PhoneExperiment.isEnabled() else { return }\n", "        guard PhoneExperiment.isEnabled() else { return nil }\n"), ("", ""), "off"),
    ("O2 a phone link can be asked for without the switch", "CO1", PHONE,
     "        guard PhoneExperiment.isEnabled() else { return nil }\n", "", "off"),
    # ---- S5a round 2: what the host keeps (R3, R4, a pairing)
    ("H53 the recovery inside a failed send writes the kept texts before the send is decided", "CB1", SERVICE,
     "            guard let recovered = revive() else {\n                undetermined = (text, role, only, before, scope, typedOn)\n",
     "            let early = revive()\n            flush()\n            guard early != nil, let recovered = machine else {\n                undetermined = (text, role, only, before, scope, typedOn)\n", "host-kept"),
    ("H54 a tick of a usable host does not write what is kept", "CB2", SERVICE,
     "        // (What a recovery inside `post`, `unpair` or `wipe` left kept.)\n        flush()\n", "", "host-kept"),
    ("H55 what is kept is not tried before a new text", "CB3", SERVICE,
     "        if hasKept { flush() }\n", "", "host-kept"),
    ("H56 a new text does not join what is kept: it overtakes it", "CB4", SERVICE,
     "        if hasKept {\n            keep(Kept(text: text, role: role, only: only, scope: scope))\n            return\n        }\n", "", "host-kept"),
    ("H57 a text kept before a wipe is written after it", "CB5", SERVICE,
     "            guard scope.wipe == link.wipeGeneration else {\n                outdatedSends += 1\n                continue\n            }\n", "", "host-kept"),
    ("H58 a text kept before a wipe that is not known is written after it", "CB7", SERVICE,
     "            guard scope.wipe == link.wipeGeneration else {\n                outdatedSends += 1\n                continue\n            }\n", "", "host-kept"),
    ("H59 a kept text is dropped although the wipe failed before its write", "CB6", SERVICE,
     "            guard scope.wipe == link.wipeGeneration else {\n", "            guard scope.wipe == link.wipeGeneration, lostSends < 0 else {\n", "host-kept"),
    ("H60 a kept text is dropped although the unknown wipe was not taken", "CB8", SERVICE,
     "            guard scope.wipe == link.wipeGeneration else {\n", "            guard scope.wipe == link.wipeGeneration, lostSends < 0 else {\n", "host-kept"),
    ("H61 a text kept for every phone is written for a phone paired since", "CB9", SERVICE,
     "            } else if meant.count != paired.count {\n", "            } else if meant.count != paired.count, lostSends < 0 {\n", "host-kept"),
    ("H62 a text kept while the files were not known never learns what it is for", "CF5", SERVICE,
     "        for index in held.indices where held[index].scope == nil { held[index].scope = scope }\n", "", "host-failures"),
    ("H52 a new process forgets the receipts (their file is read as absent)", "CP2", STORE,
     "        case .value(let bytes): return .bytes(bytes)\n", "        case .value(let bytes): return file == .receipts ? .absent : .bytes(bytes)\n", "host-crash"),
    # ---- S5a round 2: custody of the queue file (R1), the transfers of the queue into history (R2)
    ("M24 a phone's text is written to the queue while the file holds what memory does not", "CQ5", INBOUND,
     "            if item.requireSavedCarrier, !queueFileIsInCustody() {\n                transport.notDurablyAccepted()\n                return .saveUncertain\n            }\n", "", "manager-custody"),
    ("M25 before the startup pass the queue file is replaced from memory whatever it holds", "CQ3", MIDTURN,
     "        if midTurnQueueFileLeadsMemory, !earlierQueuePhoneCarriersAreInCustody() { return false }\n", "", "manager-custody"),
    ("M26 both guards of the queue file are gone (Codex's R1 as it was)", "CQ1", INBOUND,
     "            if item.requireSavedCarrier, !queueFileIsInCustody() {\n                transport.notDurablyAccepted()\n                return .saveUncertain\n            }\n",
     "            if item.requireSavedCarrier { midTurnQueueFileLeadsMemory = false }\n", "manager-custody"),
    ("M33 the guard before the startup pass also refuses a queue with Telegram messages only", "CQ4", PHONE,
     "        return onDisk.allSatisfy { !Self.isPhoneCarrier($0) || queued.contains($0.id) || lastSavedMessageIDs.contains($0.id) }\n",
     "        return onDisk.allSatisfy { queued.contains($0.id) || lastSavedMessageIDs.contains($0.id) }\n", "manager-custody"),
    ("M39 a message committed in history still holds the queue file", "CQ5", PHONE,
     "        return queueIdsKeptByFailedStartupSave.allSatisfy { !onDisk.contains($0) || queued.contains($0) || lastSavedMessageIDs.contains($0) }\n",
     "        return queueIdsKeptByFailedStartupSave.allSatisfy { !onDisk.contains($0) || queued.contains($0) }\n", "manager-custody"),
    ("M42 the phone's intake forgets what a failed startup save kept", "CQ5", MIDTURN,
     "            queueIdsKeptByFailedStartupSave = Set(uncommitted.map(\\.id))\n", "", "manager-custody"),
    ("M43 before the startup pass a file that cannot be read counts as in custody", "CQ15", PHONE,
     "            guard let onDisk = Self.storedMessageIds(at: pendingMidTurnFileURL) else { return false }\n            return onDisk.allSatisfy { queued.contains($0) || lastSavedMessageIDs.contains($0) }\n",
     "            guard let onDisk = Self.storedMessageIds(at: pendingMidTurnFileURL) else { return true }\n            return onDisk.allSatisfy { queued.contains($0) || lastSavedMessageIDs.contains($0) }\n", "manager-custody"),
    ("M27 the follow-up drain consumes a batch with a phone's message on a failed history save", "CQ6", MIDTURN,
     "            if !saved, Self.holdsPhoneCarrier(queued) {\n                pendingMidTurnMessages = queued + pendingMidTurnMessages\n                return\n            }\n", "", "manager-custody"),
    ("M30 the follow-up drain keeps a Telegram-only batch too", "CQ8", MIDTURN,
     "            if !saved, Self.holdsPhoneCarrier(queued) {\n", "            if !saved {\n", "manager-custody"),
    ("M28 the legacy drain delivers a batch with a phone's message on a failed history save", "CQ9", INBOUND,
     "        if !saved, Self.holdsPhoneCarrier(drained) {\n            pendingMidTurnMessages = drained + pendingMidTurnMessages\n            return false\n        }\n", "", "manager-custody"),
    ("M31 the legacy drain keeps a Telegram-only batch too", "CQ10", INBOUND,
     "        if !saved, Self.holdsPhoneCarrier(drained) {\n", "        if !saved {\n", "manager-custody"),
    ("M29 the startup pass starts a turn on a phone's message that was not saved", "CQ11", MIDTURN,
     "            if Self.holdsPhoneCarrier(uncommitted) {\n                hydrateHeldQueueFromDisk()\n                return\n            }\n", "", "manager-custody"),
    ("M32 the startup pass keeps a Telegram-only queue too", "CQ13", MIDTURN,
     "            if Self.holdsPhoneCarrier(uncommitted) {\n", "            if !uncommitted.isEmpty {\n", "manager-custody"),
    # ---- S5a round 2: no phone link to ask (the switch off, or no key)
    ("M34 with no link to ask the removal sites let a phone's message leave", "CO2", PHONE,
     "            return carriers.contains(where: isProtectedPhoneCarrier) ? Self.phoneNoAuthorityRefusal : nil\n",
     "            return nil\n", "off"),
    ("M38 the removal sites look at a phone's messages only when a link exists", "CW1", PHONE,
     "        let carriers = removed.filter(Self.isPhoneCarrier)\n", "        let carriers = phoneLink == nil ? [] : removed.filter(Self.isPhoneCarrier)\n", "manager-switch"),
    ("M35 with no link to ask a replacement of the stores goes on", "CG10", PHONE,
     "            return holdsLoadedPhoneCarrier() ? Self.phoneNoAuthorityRefusal : nil\n", "            return nil\n", "manager-gate"),
    ("M36 with no link to ask a replacement does not count the queue", "CG12", PHONE,
     "        if messages.contains(where: isProtectedPhoneCarrier) || pendingMidTurnMessages.contains(where: isProtectedPhoneCarrier) { return true }\n",
     "        if messages.contains(where: isProtectedPhoneCarrier) { return true }\n", "manager-gate"),
    ("M41 with no link to ask a replacement does not count a queue file not yet taken", "CQ14", PHONE,
     "        return onDisk.contains(where: isProtectedPhoneCarrier)\n    }\n\n    /// Asked before a Mind import replaces history whole", "        return false\n    }\n\n    /// Asked before a Mind import replaces history whole", "manager-custody"),
    ("M40 a link without a key is asked about receipts", "CG13", PHONE,
     "        guard let phoneLink, phoneLink.hasReceipts else { return nil }\n", "        guard let phoneLink else { return nil }\n", "manager-gate"),
    # ---- stage S5b: routing. The rule (ambientAddress)
    ("R1 a latest channel of the phone's kind is used without asking the phone link", "RA5", CHANNELS,
     "        if latest != nil, reach == .paired { return PhoneLinkService.address }\n", "        if latest != nil { return PhoneLinkService.address }\n", "manager-rule"),
    ("R2 a host whose files are not known says a phone is paired", "RA7", SERVICE,
     "        guard pause == nil, filesKnown, let link = machine else { return .notKnown }\n", "        guard pause == nil, filesKnown, let link = machine else { return .paired }\n", "manager-rule"),
    ("R3 while the phone link's files are not known the app chat is preferred to Telegram", "RA8", CHANNELS,
     "        if latest != nil, reach == .paired { return PhoneLinkService.address }\n", "        if latest != nil, reach != .none { return PhoneLinkService.address }\n", "manager-rule"),
    ("R4 the app is not a destination when it is the only channel", "RA3", CHANNELS,
     "        return reach == .none ? nil : PhoneLinkService.address\n", "        return nil\n", "manager-rule"),
    ("R5 the app chat is the last resort whether or not a phone is paired", "RA6", CHANNELS,
     "        return reach == .none ? nil : PhoneLinkService.address\n", "        return phoneLink == nil ? nil : PhoneLinkService.address\n", "manager-rule"),
    ("R6 a host with no phone paired says it reaches one", "RA5", SERVICE,
     "        return link.devices.isEmpty ? .none : .paired\n", "        return .paired\n", "manager-rule"),
    ("R7 a host with no key says who is paired is not known", "RH1", SERVICE,
     "        guard started, pause != .noKey, pause != .stopped else { return .none }\n", "        guard started, pause != .stopped else { return .none }\n", "host-reach"),
    ("R8 a stopped host says who is paired is not known", "RH6", SERVICE,
     "        guard started, pause != .noKey, pause != .stopped else { return .none }\n", "        guard pause != .noKey else { return .none }\n", "host-reach"),
    ("R10 a saved latest channel of the phone's kind is not adopted with the switch on", "RM5", CHANNELS,
     "        guard address.kind != .phone || PhoneExperiment.isEnabled() else { return }\n", "        guard address.kind != .phone else { return }\n", "manager-matrix"),
    ("R11 the update notice's destination takes the saved latest channel on trust", "RA10", UPDATE,
     "        let address = ambientAddress\n            ??", "        let address = lastUserChannelAddress ?? telegramAddress\n            ??", "manager-rule"),
    # ---- the notices that were Telegram's
    # (With no Telegram paired a nil address falls back to the rule in
    # `sendText`, so the app-only row RM1 cannot see this one: RM2 does.)
    ("R12 the notices that were Telegram's stay Telegram's with a phone link", "RM2", PHONE,
     "        phoneReach == .none ? telegramAddress : ambientAddress\n", "        telegramAddress\n", "manager-matrix"),
    ("R13 'restarted and back online' is sent to Telegram whatever the latest channel", "RM2", CONTROL,
     "        try? await sendText(\"✅ Briglia restarted and is back online.\", to: restartNoticeAddress(carried: channel))\n", "        try? await sendText(\"✅ Briglia restarted and is back online.\", to: telegramAddress)\n", "manager-matrix"),
    ("R14 'an assistant did not restart' is sent to Telegram whatever the latest channel", "RM2", CONTROL,
     "        try? await sendText(text, to: formerlyTelegramNoticeAddress)\n", "        try? await sendText(text, to: telegramAddress)\n", "manager-matrix"),
    ("R15 'update installed' is sent to Telegram whatever the latest channel", "RM2", CONTROL,
     "installed — Briglia restarted and is back online.\", to: restartNoticeAddress(carried: channel))\n", "installed — Briglia restarted and is back online.\", to: telegramAddress)\n", "manager-matrix"),
    ("R16 the disk-full pause notice is Telegram's whatever the latest channel", "RN1", CONTROL,
     "        guard let address = formerlyTelegramNoticeAddress else { return }\n", "        guard let address = telegramAddress else { return }\n", "manager-matrix"),
    # ---- a destination chosen before an await
    ("R17 the mid-turn text of a turn nobody asked for goes where the latest channel was when the turn began", "RR3", CHANNELS,
     "        let address = ambientTurn && phoneLink != nil ? replyAddress : address\n", "", "manager-replies"),
    ("R18 the channel generation of the app chat does not move when its phones change", "RN2", PHONE,
     "        NoticeChannelGenerations.bump(.phone)\n", "", "manager-matrix"),
    ("R19 an open notice series for the app chat survives a change of its phones", "RN2", PHONE,
     "        invalidateNoticeSeries(kind: .phone)\n", "", "manager-matrix"),
    ("R20 the host does not tell a change of its phones", "RH5", SERVICE,
     "            audience = current\n            carriers?.phoneAudienceChanged()\n", "            audience = current\n", "host-reach"),
    # ---- what moves the latest channel
    ("R21 a text the assistant took does not count as use", "RL2", PHONE,
     "        case .startedTurn(saved: true), .queuedForRunningTurn(saved: true), .heldUntilHistoryLoads:\n            noteUserActivity(on: PhoneLinkService.address)\n",
     "        case .startedTurn(saved: true), .queuedForRunningTurn(saved: true), .heldUntilHistoryLoads:\n            break\n", "manager-latest"),
    ("R22 a text that is already stored (a resend) counts as use", "RL2", PHONE,
     "        case .startedTurn(saved: true), .queuedForRunningTurn(saved: true), .heldUntilHistoryLoads:\n            noteUserActivity",
     "        case .startedTurn(saved: true), .queuedForRunningTurn(saved: true), .heldUntilHistoryLoads, .alreadyStored:\n            noteUserActivity", "manager-latest"),
    ("R23 a text counts as use before it is known whether it was taken", "RL3", PHONE,
     "        let acceptance = await acceptInbound(", "        noteUserActivity(on: PhoneLinkService.address)\n        let acceptance = await acceptInbound(", "manager-latest"),
    ("R24 a text that joins a running turn does not count as use", "RL4", PHONE,
     "        case .startedTurn(saved: true), .queuedForRunningTurn(saved: true), .heldUntilHistoryLoads:\n            noteUserActivity",
     "        case .startedTurn(saved: true), .heldUntilHistoryLoads:\n            noteUserActivity", "manager-latest"),
    ("R25 a pairing does not count as use (the manager)", "RL1", PAIRING,
     "    func phoneWasPaired(_ device: LinkDevice) {\n        noteUserActivity(on: PhoneLinkService.address)\n", "    func phoneWasPaired(_ device: LinkDevice) {\n", "manager-latest"),
    ("R26 the host does not tell a pairing", "RH2", SERVICE,
     "                paired += 1\n                carriers?.phoneWasPaired(device)\n", "                paired += 1\n", "host-reach"),
    ("R27 a recovery that finds a phone paired is told as a pairing", "RH3", SERVICE,
     "            audience = current\n            carriers?.phoneAudienceChanged()\n", "            audience = current\n            carriers?.phoneAudienceChanged()\n            if let found = now.first { carriers?.phoneWasPaired(found) }\n", "host-reach"),
    ("R28 the latest channel is saved only in memory", "RR2", CHANNELS,
     "            Prefs.store.set(data, forKey: lastUserChannelDefaultsKey)\n", "", "manager-replies"),
    # ---- a phone's text and the startup
    ("R29 the host hands a text to the inbound core while the assistant does not take texts", "RH7", SERVICE,
     "            guard carriers.phoneIntakeIsOpen else { return }\n", "", "host-reach"),
    ("R30 the assistant takes a phone's texts before its startup recovery has run", "RS1", PHONE,
     "        (startupRecoveryDone || Self.phoneIntakeIgnoresStartupForTesting) && !phoneExitPending\n", "        !phoneExitPending\n", "manager-startup"),
    ("R31 the startup says its recovery has run when it begins", "RS1", INBOUND,
     "        isStartingPolling = true\n        defer { isStartingPolling = false }\n", "        isStartingPolling = true\n        startupRecoveryDone = true\n        defer { isStartingPolling = false }\n", "manager-startup"),
    ("R32 the startup never says its recovery has run", "RS2", INBOUND,
     "        startupRecoveryDone = true\n        \n", "        \n", "manager-startup"),
    # ---- Codex S5a round 2, note 1: what the host keeps, at its limit
    ("R33 the undetermined send displaces a kept text at the limit", "RH10", SERVICE,
     "            held.insert(Kept(text: pending.text, role: pending.role, only: pending.only, scope: pending.scope, typedOn: pending.typedOn), at: 0)\n",
     "            held.insert(Kept(text: pending.text, role: pending.role, only: pending.only, scope: pending.scope, typedOn: pending.typedOn), at: 0)\n            if held.count > Self.maximumHeldSends { held.removeLast(); lostSends += 1 }\n", "host-reach"),
    ("R34 keep takes a 65th text", "RH9", SERVICE,
     "    private func keep(_ item: Kept) {\n        if held.count >= Self.maximumHeldSends {\n", "    private func keep(_ item: Kept) {\n        if held.count > Self.maximumHeldSends {\n", "host-reach"),
    # ---- second session: the answers to a Telegram update go to Telegram while it is handled (O1)
    ("R35 the reply scope is not read: a command's later answers follow the latest channel", "RC1", CHANNELS,
     "        if let scope = Self.telegramReplyScope, scope.isOpen, let telegram = telegramAddress { return telegram }\n", "", "manager-command"),
    ("R36 the poll loop hands an update over outside a reply scope", "RC1", CHANNELS,
     "        await inTelegramReplyScope { await processUpdate(update) }\n", "        await processUpdate(update)\n", "manager-command"),
    ("R37 the settings writer's task runs a command's body outside a reply scope", "RC2", SETTINGS,
     "        let fromTelegram = Self.telegramReplyScope?.isOpen == true\n", "        let fromTelegram = false\n", "manager-command"),
    ("R38 a reply scope stays open after its handler ended", "RC3", CHANNELS,
     "        await Self.$telegramReplyScope.withValue(scope) { await body() }\n        scope.close()\n",
     "        await Self.$telegramReplyScope.withValue(scope) { await body() }\n", "manager-command"),
    ("R39 a reply scope is made with no phone link", "RC4", CHANNELS,
     "        guard phoneLink != nil, fromTelegram else {\n", "        guard fromTelegram else {\n", "manager-command"),
    # ---- second session: a text for nobody (O2), the notices with no phone (O3)
    ("R40 a text for every phone with no phone paired is taken", "RH12", SERVICE,
     "        if only == nil, link.devices.isEmpty { return .refused(.noPhone) }\n", "", "host-reach"),
    ("R41 the same, seen from the assistant: a reply to a phone that left is taken without a word", "RR4", SERVICE,
     "        if only == nil, link.devices.isEmpty { return .refused(.noPhone) }\n", "", "manager-replies"),
    ("R42 with a phone link and no phone, the notices that were Telegram's follow the latest channel", "RA11", PHONE,
     "        phoneReach == .none ? telegramAddress : ambientAddress\n", "        phoneLink == nil ? telegramAddress : ambientAddress\n", "manager-rule"),
    # ---- second session: the builder's weak spots
    ("R43 the startup says its recovery has run once polling is marked on, before its passes", "RS3", INBOUND,
     "        isPolling = true\n        shouldResumePollingOnLaunch = true\n", "        isPolling = true\n        startupRecoveryDone = true\n        shouldResumePollingOnLaunch = true\n", "manager-startup"),
    ("R44 an alert of the self-retrying stores is sent to Telegram first", "RM2", CHANNELS,
     "        guard let address = replyAddress, let channel = channels[address.kind] else { return false }\n",
     "        guard let address = telegramAddress ?? replyAddress, let channel = channels[address.kind] else { return false }\n", "manager-matrix"),
    ("R45 a sign-in address typed in the app does not count as use", "RL6", PHONE,
     "        noteUserActivity(on: PhoneLinkService.address)\n        let taken = await takeSignInPaste(text)\n", "        let taken = await takeSignInPaste(text)\n", "manager-latest"),
    ("R46 with two phones, the app chat's generation does not move when one leaves", "RP2", PHONE,
     "        NoticeChannelGenerations.bump(.phone)\n", "", "manager-twophones"),
    ("R47 the reply of a turn nobody asked for (a real reminder, watcher fire, job, email) goes to Telegram first", "RT1", MIDTURN,
     "            let turnReplyAddress = userMessage.originChannel ?? replyAddress\n", "            let turnReplyAddress = userMessage.originChannel ?? telegramAddress ?? replyAddress\n", "manager-triggers"),
    ("R48 with two phones, a text for every phone is refused when one is left", "RP3", SERVICE,
     "        if only == nil, link.devices.isEmpty { return .refused(.noPhone) }\n", "        if only == nil, link.devices.count < 2 { return .refused(.noPhone) }\n", "manager-twophones"),
    # Codex round 1, R1: the disk-full recovery follows the latest channel.
    ("R49 the disk-full recovery goes where its pause went, whatever the latest channel is now (the stale target)", "RV1", CONTROL,
     "        if phoneReach != .none, let latest = formerlyTelegramNoticeAddress, series.target != .wire(latest) {\n",
     "        if false, let latest = formerlyTelegramNoticeAddress, series.target != .wire(latest) {\n", "manager-recovery"),
    ("R50 an unsent episode does not coalesce when a phone is paired: its recovery is moved first", "RV4", CONTROL,
     "        if series.retractUnsentTail(Self.durabilityStallEntryText) { return }\n        if phoneReach != .none,",
     "        if phoneReach == .none, series.retractUnsentTail(Self.durabilityStallEntryText) { return }\n        if phoneReach != .none,", "manager-recovery"),
    ("R51 a moved recovery that is still unsent cancels out with the next pause on its channel", "RV6", CONTROL,
     "            if series.retractUnsentTail(Self.durabilityStallRecoveryText), !durabilityStallRecoveryMoved {\n",
     "            if series.retractUnsentTail(Self.durabilityStallRecoveryText) {\n", "manager-recovery"),
    ("R52 the pause's series lives on after its recovery went to another channel (a pause being retried is sent later)", "RV7", CONTROL,
     "        series.invalidate()\n        guard let next = makeNoticeSeries(target: .wire(latest), awaitingCapture: false) else { return }\n",
     "        guard let next = makeNoticeSeries(target: .wire(latest), awaitingCapture: false) else { return }\n", "manager-recovery"),
    ("R53 the recovery is moved though the identity of the pause's channel changed", "RV8", CONTROL,
     "        guard case .wire(let former) = series.target,\n              NoticeChannelGenerations.current(former.kind) == series.generation else { return }\n        series.invalidate()\n",
     "        series.invalidate()\n", "manager-recovery"),
    ("R54 with no phone link the recovery reads the destination again instead of using the pause's series", "RV11", CONTROL,
     "        if phoneReach != .none, let latest = formerlyTelegramNoticeAddress, series.target != .wire(latest) {\n",
     "        if let latest = formerlyTelegramNoticeAddress, series.target != .wire(latest) {\n", "manager-recovery"),
    ("R55 with a phone link and no phone left the recovery reads the destination again", "RV12", CONTROL,
     "        if phoneReach != .none, let latest = formerlyTelegramNoticeAddress, series.target != .wire(latest) {\n",
     "        if phoneLink != nil, let latest = formerlyTelegramNoticeAddress, series.target != .wire(latest) {\n", "manager-recovery"),
    ("R56 while the phone link's files are not known the recovery stays with the pause's series", "RV10", CONTROL,
     "        if phoneReach != .none, let latest = formerlyTelegramNoticeAddress, series.target != .wire(latest) {\n",
     "        if phoneReach == .paired, let latest = formerlyTelegramNoticeAddress, series.target != .wire(latest) {\n", "manager-recovery"),
    # ---- stage S6 (pairing): the code, several phones, the copy, removal, reset
    ("P1 the code's format bits are masked with another pattern", "QR1", QR,
     "        let bits = (data << 10 | remainder) ^ 0x5412\n", "        let bits = (data << 10 | remainder) ^ 0x5413\n", "host-qr"),
    ("P2 version 10 is said to hold one byte more than it does", "QR2", QR,
     "        return data - (version < 10 ? 2 : 3)\n", "        return data - 2\n", "host-qr"),
    ("P3 a text is copied to the other phones whether or not the assistant took it", "MR2", SERVICE,
     "            if saved.first, let audience { mirror(text, typedOn: item.device, for: audience) }\n",
     "            if let audience { mirror(text, typedOn: item.device, for: audience) }\n", "host-mirror"),
    ("P4 who gets the copy is looked at after the assistant returned, not when the text was handed over", "MR5", SERVICE,
     "            if saved.first, let audience { mirror(text, typedOn: item.device, for: audience) }\n",
     "            if saved.first, audience != nil { mirror(text, typedOn: item.device, for: Scope(link)) }\n", "host-mirror"),
    ("P5 the copy also goes back to the phone that typed the text", "MR1", SERVICE,
     "        let others = audience.audience.keys.filter { !LinkText.same($0, sender.hex) }.sorted()\n",
     "        let others = audience.audience.keys.sorted()\n", "host-mirror"),
    ("P6 the copy goes in front of what is kept", "MR7", SERVICE,
     "            held.append(Kept(text: text, role: .user, only: key, scope: audience, typedOn: sender))\n",
     "            held.insert(Kept(text: text, role: .user, only: key, scope: audience, typedOn: sender), at: 0)\n", "host-mirror"),
    ("P7 the copy is written as the assistant's text", "MR1", SERVICE,
     "            held.append(Kept(text: text, role: .user, only: key, scope: audience, typedOn: sender))\n",
     "            held.append(Kept(text: text, role: .assistant, only: key, scope: audience, typedOn: sender))\n", "host-mirror"),
    ("P8 Remove and erase is carried out as a plain removal", "RX2", SERVICE,
     "            let effects = try link.unpair(device, erase: erase, now: clock.now())\n",
     "            let effects = try link.unpair(device, erase: false, now: clock.now())\n", "host-removal"),
    ("P9 with no phone paired the assistant does not listen for a removed phone that is owed an erase", "RX4", SERVICE,
     "        return !link.devices.isEmpty || link.pairingIsOpen(now: now) || link.hasRemovedToTell(now: now)\n",
     "        return !link.devices.isEmpty || link.pairingIsOpen(now: now)\n", "host-removal"),
    ("P10 a text kept for every phone of an earlier pairing is written for whoever is paired now", "RX6", SERVICE,
     "            } else if meant.count != paired.count {\n", "            } else if false {\n", "host-removal"),
    ("P11 a reset leaves the assistant's key", "RZ1", SERVICE,
     "        guard (try? keys.remove()) != nil else { return .unknown }\n", "", "host-reset"),
    ("P12 a reset removes the pairings file last (a phone of before stays paired when a later step fails)", "RZ6", SERVICE,
     "        for name in [LinkFile.pairings.rawValue, LinkFile.receipts.rawValue, LinkFile.outbox.rawValue, PhoneLinkDisk.relaysFileName] {\n",
     "        for name in [LinkFile.receipts.rawValue, LinkFile.outbox.rawValue, PhoneLinkDisk.relaysFileName, LinkFile.pairings.rawValue] {\n", "host-reset"),
    ("P13 a reset does not wait for a phone's text that is inside the assistant", "RZ3", SERVICE,
     "        guard !draining, waiting.isEmpty else { return .refused(.busy) }\n", "", "host-reset"),
    ("P14 a reset keeps what the host had kept to send", "RZ1", SERVICE,
     "        lostSends += held.count\n        held = []\n        undetermined = nil\n        known = [:]\n",
     "        undetermined = nil\n        known = [:]\n", "host-reset"),
    ("P15 a reset of a stopped host is carried out", "RZ4", SERVICE,
     "    func reset() -> PhoneLinkOutcome {\n        guard started else { return .refused(.stopped) }\n", "    func reset() -> PhoneLinkOutcome {\n", "host-reset"),
    ("P16 a new code names the default relay addresses while a phone is paired", "PG8", SERVICE,
     "        if pause == nil, filesKnown, let link = machine, !link.devices.isEmpty, let saved = relayAddresses(), !saved.isEmpty {\n            relays = saved\n        }\n",
     "", "host-pairing"),
    ("P17 cancelling a code leaves it open", "PG2", SERVICE,
     "        link.cancelPairing()\n        machine = link\n        openOffer = 0\n", "        machine = link\n        openOffer = 0\n", "host-pairing"),
    ("P18 a reset that did not finish writes the mark that releases the phones' messages", "MZ5", PAIRING,
     "        case .unknown:\n            return PhoneAnswer(ok: false, code: \"unknown_outcome\", message: \"The reset did not finish (the disk reported a failure). Run it again.\")\n",
     "        case .unknown:\n            Prefs.store.set(Date().timeIntervalSince1970, forKey: Self.phoneCarriersReleasedKey)\n            return PhoneAnswer(ok: false, code: \"unknown_outcome\", message: \"The reset did not finish (the disk reported a failure). Run it again.\")\n", "manager-reset"),
    ("P19 after a reset no message of a phone is held, whenever it was stored", "MZ3", PAIRING,
     "        return message.timestamp > released\n", "        return false\n", "manager-reset"),
    ("P20 a reset that was taken writes no mark (the messages of before stay held)", "MZ2", PAIRING,
     "            Prefs.store.set(mark.timeIntervalSince1970, forKey: Self.phoneCarriersReleasedKey)\n", "", "manager-reset"),
    ("P21 a phone's message is stamped by the clock alone (a clock that went back leaves it older than the reset)", "MZ4", PHONE,
     "        if let released = phoneCarriersReleasedThrough, stamp <= released { stamp = released.addingTimeInterval(0.001) }\n", "", "manager-reset"),
    ("P22 the pairing notice also goes to the phone that was just paired", "MP2", PAIRING,
     "        phoneLink?.notifyPhones(text, except: device.key)\n", "        phoneLink?.notifyPhones(text, except: nil)\n", "manager-pairing"),
    ("P23 the pairing notice follows the latest channel instead of going to Telegram", "MP2", PAIRING,
     "        Task { [weak self] in try? await self?.sendText(text, to: telegram) }\n", "        Task { [weak self] in try? await self?.sendText(text) }\n", "manager-pairing"),
    ("P24 a removal asked on Telegram also sends the separate notice there", "MP6", PAIRING,
     "            if tellTelegram, !Self.phoneSecurityNoticesMutedForTesting, let telegram = telegramAddress {\n",
     "            if !Self.phoneSecurityNoticesMutedForTesting, let telegram = telegramAddress {\n", "manager-pairing"),
    ("P25 a name two phones share is taken for the first of them", "MP4", PAIRING,
     "        if byName.count == 1 { return .success(byName[0]) }\n", "        if let first = byName.first { return .success(first) }\n", "manager-pairing"),
    ("P26 the surface's Remove and erase is carried out as a plain removal", "MP6", PAIRING,
     "        switch link.unpair(entry.key, erase: erase) {\n", "        switch link.unpair(entry.key, erase: false) {\n", "manager-pairing"),
    ("P27 with the switch off /phones and /unpair are commands", "CO7", CONTROL,
     "        case \"/phones\" where PhoneExperiment.isEnabled(), \"/telefoni\" where PhoneExperiment.isEnabled():\n", "        case \"/phones\", \"/telefoni\":\n", "off"),
    ("P28 with the switch off the menu page has a phone card", "CO7", MENUPHONE,
     "    var enabled: () -> Bool = { PhoneExperiment.isEnabled() && !MenuChild.active }\n", "    var enabled: () -> Bool = { !MenuChild.active }\n", "off"),
    ("P29 with the switch off the status of the phone surface is filled in", "CO6", PAIRING,
     "        var out: [String: Any] = [\"available\": PhoneExperiment.isEnabled()]\n        guard PhoneExperiment.isEnabled() else { return out }\n",
     "        var out: [String: Any] = [\"available\": PhoneExperiment.isEnabled()]\n", "off"),
    ("P30 a laboratory relay list is read with the switch off", "CO7", PAIRING,
     "        guard PhoneExperiment.isEnabled(environment), let raw = environment[\"BRIGLIA_PHONE_LAB_RELAYS\"] else { return [] }\n",
     "        guard let raw = environment[\"BRIGLIA_PHONE_LAB_RELAYS\"] else { return [] }\n", "off"),
    ("P31 a laboratory relay list may name a relay that is not on this machine", "CO7", PAIRING,
     "            .filter { (try? RelayEndpoint(loopback: $0)) != nil }\n", "            .filter { RelayAddress($0) != nil }\n", "off"),
    ("P32 the page keeps showing a code after a phone used it", "ME4", MENUPHONE,
     "                phoneCode = nil\n                out[\"just_paired\"] = joined\n", "                out[\"just_paired\"] = joined\n", "menu-phone"),
    ("P33 the page's Remove and erase reaches the assistant as a plain removal", "ME7", MENUPHONE,
     "            let reply = try change([\"action\": \"unpair\", \"phone\": str(body, \"id\"), \"erase\": erase])\n",
     "            let reply = try change([\"action\": \"unpair\", \"phone\": str(body, \"id\"), \"erase\": false])\n", "menu-phone"),
    ("P34 a menu opened while Briglia is stopped shows no card", "ME2", MENUPHONE,
     "        guard let remote = env.phone.remote else {\n            phoneCode = nil\n            return [\"running\": false]\n        }\n",
     "        guard let remote = env.phone.remote else {\n            phoneCode = nil\n            return nil\n        }\n", "menu-phone"),
    # ---- stage S6, second session
    ("P35 a pairing request is opened while the assistant is not taking pairings", "PH1", SERVICE,
     "                gate.admitsSigner($0, now: now) && (pairings || gate.knows($0, now: now))\n", "                gate.admitsSigner($0, now: now)\n", "host-pairing2"),
    ("P36 the assistant says it takes pairings while its memory is being replaced", "MQ6", PAIRING,
     "    var phonePairingIsAdmitted: Bool { !admissionPaused && !isRestoringMind }\n", "    var phonePairingIsAdmitted: Bool { !admissionPaused }\n", "manager-pairing2"),
    ("P37 the offers have no numbers of their own", "PH4", SERVICE,
     "        offers += 1\n        openOffer = Self.nextOfferNumber()\n", "        offers += 1\n        openOffer = 1\n", "host-pairing2"),
    ("P38 a surface that ends its own offer ends whatever offer is open", "PH4", SERVICE,
     "        if let serial, serial != openOffer { return }\n", "", "host-pairing2"),
    ("P39 the menu page goes on showing a code that a newer one ended", "ME9", MENUPHONE,
     "            } else if !open || Int64(now().timeIntervalSince1970) >= code.expiresAt || (serial != 0 && serial != code.serial) {\n",
     "            } else if !open || Int64(now().timeIntervalSince1970) >= code.expiresAt {\n", "menu-phone"),
    ("P40 the relay connections stay for ever when nothing is left to hear", "PH6", SERVICE,
     "        flush()\n        unplugIfIdle()\n", "        flush()\n", "host-pairing2"),
    ("P41 a notice that cannot be kept for the other phones is dropped without a count", "PH8", SERVICE,
     "            // the notice is not kept for whoever the recovery finds. Said.\n            lostSends += 1\n", "            // the notice is not kept for whoever the recovery finds. Said.\n", "host-pairing2"),
    ("P42 a text kept with no phone link to ask is bound to whoever is paired when it is next looked at", "PH13", SERVICE,
     "        for index in held.indices where held[index].scope == nil { held[index].scope = scope }\n",
     "        if !link.devices.isEmpty { for index in held.indices where held[index].scope == nil { held[index].scope = scope } }\n", "host-pairing2"),
    ("P43 a phone's name keeps its control characters", "MQ7", PAIRING,
     "            case .control, .format, .lineSeparator,", "            case .format, .lineSeparator,", "manager-pairing2"),
    ("P44 a phone's name keeps its line separators", "MQ7", PAIRING,
     "            case .control, .format, .lineSeparator, .paragraphSeparator,", "            case .control, .format, .paragraphSeparator,", "manager-pairing2"),
    ("P45 /unpair takes a trailing 'erase' for the flag also when it is part of the phone's name", "MQ2", PAIRING,
     "        if explicitErase == nil, !wholeIsAPhone, let last = parts.last,", "        if explicitErase == nil, let last = parts.last,", "manager-pairing2"),
    ("P46 a code, a removal and a reset are not refused while memory is being replaced", "MQ5", PAIRING,
     "        if isRestoringMind {\n            return PhoneSurfaceRefusal(code: \"restoring\", text: \"Briglia is replacing its memory right now. Try again in a moment.\")\n        }\n", "", "manager-pairing2"),
    ("P47 a code, a removal and a reset are not refused while an update has paused the assistant", "MQ5", PAIRING,
     "        if admissionPaused { return PhoneSurfaceRefusal(code: \"updating\", text: Self.updatingRefusal) }\n", "", "manager-pairing2"),
    ("P48 the surface's entry does not look at the switch", "CO8", PAIRING,
     "        guard PhoneExperiment.isEnabled() else {\n            return [\"ok\": false, \"message\": \"The phone app is not available in this version yet.\"]\n        }\n", "", "off"),
    ("P49 the admission guard does not look at the switch", "CO8", PAIRING,
     "        guard PhoneExperiment.isEnabled() else {\n            return PhoneSurfaceRefusal(code: \"unavailable\", text: \"The phone app is not available in this version yet.\")\n        }\n        if isRestoringMind", "        if isRestoringMind", "off"),
    ("P50 the command list names the phone commands with the switch off", "CO8", CONTROL,
     "            if PhoneExperiment.isEnabled() { list += \"\\n\\n\" + Self.phoneCommandLines }\n", "            list += \"\\n\\n\" + Self.phoneCommandLines\n", "off"),
    ("P51 the phone key is not edit-protected", "KP2", CATALOG,
     "        Entry(key: KeychainHelper.phoneLinkKeyKey, treatment: .redact, editProtected: true),", "        Entry(key: KeychainHelper.phoneLinkKeyKey, treatment: .redact),", "host-pairing2"),
    ("P52 the phone key is not masked where the secret store is read", "KP1", CATALOG,
     "            if let value = storedValue(key) { masked = masked.replacingOccurrences(of: value, with: \"\\(placeholderPrefix)\\(key)]\") }\n", "", "host-pairing2"),
    ("P53 the copy is not made when the phone that typed is no longer paired", "PH9", SERVICE,
     "            if saved.first, let audience { mirror(text, typedOn: item.device, for: audience) }\n",
     "            if saved.first, let audience, link.devices.contains(where: { LinkText.same($0.key.hex, item.device.hex) }) { mirror(text, typedOn: item.device, for: audience) }\n", "host-pairing2"),
    ("P54 the copy is made although the link was recovered while the text was inside", "PH12", SERVICE,
     "            guard started, mine == epoch, usable(), var link = machine else {\n                recoverSoon = true\n                continue\n            }\n            let effects = link.carrierOutcome(item, saved.outcome, now: clock.now())",
     "            if saved.first, mine != epoch, let audience { mirror(text, typedOn: item.device, for: audience) }\n            guard started, mine == epoch, usable(), var link = machine else {\n                recoverSoon = true\n                continue\n            }\n            let effects = link.carrierOutcome(item, saved.outcome, now: clock.now())", "host-pairing2"),
    ("P55 after a restart the assistant does not listen for a code that is still open", "PH2", SERVICE,
     "        return !link.devices.isEmpty || link.pairingIsOpen(now: now) || link.hasRemovedToTell(now: now)\n",
     "        return !link.devices.isEmpty || (offers > 0 && link.pairingIsOpen(now: now)) || link.hasRemovedToTell(now: now)\n", "host-pairing2"),
    ("P56 a removal asked in the terminal is not told on Telegram", "MQ3", CONTROL,
     "fromTelegram: Self.telegramReplyScope?.isOpen == true)", "fromTelegram: true)", "manager-pairing2"),
    ("P57 a removed phone that is told again is not listened for after a restart (a plain removal)", "PH5", SERVICE,
     "        return !link.devices.isEmpty || link.pairingIsOpen(now: now) || link.hasRemovedToTell(now: now)\n",
     "        return !link.devices.isEmpty || link.pairingIsOpen(now: now) || !link.erasuresOwed(now: now).isEmpty\n", "host-pairing2"),
    ("P58 the menu's Cancel ends whatever code is open, not its own", "ME9", MENUPHONE,
     "            if let code = phoneCode { _ = try change([\"action\": \"pair_cancel\", \"serial\": code.serial]) }\n",
     "            _ = try change([\"action\": \"pair_cancel\"])\n", "menu-phone"),
    # ---- stage S6, correction round 2 (Codex R2, N1)
    ("P59 a phone request of the page is not checked before it changes the assistant (a request whose link was replaced after its admission still acts)", "ME10", MENUPHONE,
     "            try checkpoint()\n            return remote(request)\n", "            return remote(request)\n", "menu-phone"),
    ("P60 a phone request of the page acts on a ticket taken when its task runs, not on the one it was admitted under", "ME11", MENUWORKFLOW,
     "            try validity.check(admission)\n            try checkpoint()\n", "            try checkpoint()\n", "menu-phone"),
    ("P61 the number of an open offer outlives a recovery from the files (a surface goes on showing a code that a failed save may have ended)", "PH16", SERVICE,
     "        // used, runs out or is replaced.\n        openOffer = 0\n", "        // used, runs out or is replaced.\n", "host-pairing2"),
    ("P62 a code whose save failed is said in the words of a save that changed nothing", "MQ9", PAIRING,
     "        case .failure(.storage):\n", "        case .failure(.storage) where false:\n", "manager-pairing2"),
    # ---- stage S7, step 0 (Codex's notes on S6, round 2)
    ("P63 a code whose number the assistant no longer knows is said by the page as no longer valid", "ME14", MENUPHONE,
     "|| (serial != 0 && serial != code.serial) {\n", "|| serial != code.serial {\n", "menu-phone"),
    ("P64 briglia phone pair says a code whose number the assistant no longer knows has ended", "ME15", PHONECOMMAND,
     "        if openSerial == 0 { return .untracked }\n", "", "menu-phone"),
    # ---- stage S7 (lifecycle)
    ('L1 the hook before an exec does not write what the host kept (a text in memory ends with the process)', 'LX1', SERVICE,
     '        if hasKept, usable() { flush() }\n        var drained = true\n',
     '        var drained = true\n', 'host-exit'),
    ("L2 the wait for a relay's acceptance runs past its bound", 'LX2', SERVICE,
     '            let deadline = ProcessInfo.processInfo.systemUptime + max(0, drainSeconds)\n',
     '            let deadline = ProcessInfo.processInfo.systemUptime + max(0, drainSeconds) + 4\n', 'host-exit'),
    ("L3 the hook does not wait for a relay's acceptance at all", 'LX2', SERVICE,
     '        if let set, usable() {\n            drained = false\n',
     '        if let set, usable(), set !== set {\n            drained = false\n', 'host-exit'),
    ('L4 the hook waits out its bound with no relay connected', 'LX3', SERVICE,
     '                if status.up == 0 || ProcessInfo.processInfo.systemUptime >= deadline { break }\n',
     '                if ProcessInfo.processInfo.systemUptime >= deadline { break }\n', 'host-exit'),
    ('L5 the hook leaves the link running at the exec', 'LX1', SERVICE,
     '        exitDrained = drained\n        await stop()\n',
     '        exitDrained = drained\n', 'host-exit'),
    ('L6 an internet socket is counted and not marked close-on-exec', 'LX4', SERVICE,
     '            if fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) == 0 { marked += 1 }\n',
     '            marked += 1\n', 'host-exit'),
    ('L7 every socket is marked close-on-exec, not only the internet ones', 'LX4', SERVICE,
     '            guard family == AF_INET || family == AF_INET6 else { continue }\n',
     '', 'host-exit'),
    ('L8 with no phone key a wipe is refused as files not known', 'LW6', SERVICE,
     '        if pause == .noKey {\n            switch Self.wipeFiles(disk: disk, now: clock.now()) {\n',
     '        if pause == .keyUnreadable {\n            switch Self.wipeFiles(disk: disk, now: clock.now()) {\n', 'host-wipe'),
    ('L9 the file-only wipe does not say which file cannot be read', 'LF3', SERVICE,
     '        guard link.currentPhase == .ready else {\n            if case .paused(let file) = link.currentPhase { return .unreadable(file.rawValue) }\n            return .failed\n        }\n        let before = link.wipeGeneration\n',
     '        let before = link.wipeGeneration\n', 'host-filewipe'),
    ('L10 the file-only wipe says taken for a generation that was not saved', 'LF4', SERVICE,
     '        guard after.wipeGeneration > before else { return .failed }\n',
     '', 'host-filewipe'),
    ('L11 the file-only wipe writes files where none were', 'LF2', SERVICE,
     '        guard present else { return .nothing }\n',
     '', 'host-filewipe'),
    ('L12 the file-only wipe says clean when the log could not be cleared', 'LF4', SERVICE,
     '        return .taken(clean: disk.failedSaves == failures)\n',
     '        return .taken(clean: true)\n', 'host-filewipe'),
    ("L13 the offers' numbers start again with every host", 'LO1', SERVICE,
     '        openOffer = Self.nextOfferNumber()\n',
     '        openOffer = offers\n', 'host-life'),
    ('L14 a phone that was heard once counts as connected for ever', 'LO2', SERVICE,
     '        return last.adding(seconds: AssistantLink.presenceSeconds) >= clock.now()\n',
     '        return last.adding(seconds: AssistantLink.presenceSeconds * 1_000) >= clock.now()\n', 'host-life'),
    ('L15 a removed phone is still counted as heard', 'LO2', SERVICE,
     '            known[hex] = nil\n            heard[hex] = nil\n',
     '            known[hex] = nil\n', 'host-life'),
    ('L16 a text that waits in the host with the intake closed counts as inside the assistant', 'LO3', SERVICE,
     '    var isHandingOver: Bool { started && handing }\n',
     '    var isHandingOver: Bool { started && (handing || !waiting.isEmpty) }\n', 'host-life'),
    ('L17 a text handed to the inbound core is not counted as inside the assistant', 'LO3', SERVICE,
     '            handing = true\n            let saved = await carriers.savePhoneCarrierReportingFirst(id: carrierID, text: text)\n',
     '            let saved = await carriers.savePhoneCarrierReportingFirst(id: carrierID, text: text)\n', 'host-life'),
    ('L18 an address handed to the sign-in is not counted as inside the assistant', 'LO3', SERVICE,
     '        handing = true\n        let reply = await carriers.takePhoneSignIn(text)\n',
     '        let reply = await carriers.takePhoneSignIn(text)\n', 'host-life'),
    ('L19 a text that waits for the assistant does not hold a replacement back', 'LO3', SERVICE,
     '    var isQuietForReplacement: Bool { !started || (!draining && !handing && waiting.isEmpty && requestsInFlight == 0) }\n',
     '    var isQuietForReplacement: Bool { !started || !handing }\n', 'host-life'),  # (S8: anchor follows the requests-in-flight term)
    ("L20 a wipe is asked for while the link's files are not known", 'LW4', SERVICE,
     '        if pause == .noKey { return true }\n        return usable()\n',
     '        return true\n', 'host-wipe'),
    ("N1 the wipe does not raise the phone link's generation", 'WM1', LIFE,
     '        switch link.wipeForUserData() {\n        case .taken:\n',
     '        switch PhoneLinkOutcome.taken {\n        case .taken:\n', 'manager-wipe'),
    ("N2 the phone link's generation is raised after the conversation was deleted", 'WM2', PERSISTENCE,
     ('        switch commitPhoneWipe() {\n        case .done(let note):\n            if let note { failures.append(note) }\n        case .refused(let why):\n            await restartEmailPollingAfterAbortedWipe()\n            return ["ABORTED: \\(why) — nothing was deleted"]\n        case .notKnown(let why):\n            await restartEmailPollingAfterAbortedWipe()\n            return ["ABORTED: \\(why). Nothing else was deleted; run /deleteuserdata again"]\n        }\n', '        clearConversation()\n        if !saveConversation() { failures.append("conversation file: write failed") }\n'),
     ('', '        clearConversation()\n        if !saveConversation() { failures.append("conversation file: write failed") }\n        switch commitPhoneWipe() {\n        case .done(let note):\n            if let note { failures.append(note) }\n        case .refused(let why):\n            await restartEmailPollingAfterAbortedWipe()\n            return ["ABORTED: \\(why) — nothing was deleted"]\n        case .notKnown(let why):\n            await restartEmailPollingAfterAbortedWipe()\n            return ["ABORTED: \\(why). Nothing else was deleted; run /deleteuserdata again"]\n        }\n'), 'manager-wipe'),
    ("N3 a wipe is still refused while a phone's message is unconfirmed", 'WM4', LIFE,
     '        guard let link = phoneLink else { return nil }\n        return link.canWipeNow ? nil : Self.phoneWipeFilesWords\n',
     '        return phoneReplacementRefusal()\n', 'manager-wipe'),
    ("N4 a wipe whose phone link's files are not known is refused only after it cancelled and marked", 'WM5', LIFE,
     '        return link.canWipeNow ? nil : Self.phoneWipeFilesWords\n',
     '        return link.canWipeNow ? nil : nil\n', 'manager-wipe'),
    ("N5 the wipe does not wait for a phone's text that is being taken in", 'WM6', PERSISTENCE,
     '        if let why = await phoneLinkQuietForReplacement(timeoutSeconds: Self.phoneWipeQuietSecondsForTesting ?? 10) {\n            return ["ABORTED: \\(why) — nothing was deleted; try again in a moment"]\n        }\n',
     '', 'manager-wipe'),
    ("N6 with the switch off a wipe leaves the phone link's files as they were", 'WM8', LIFE,
     '        guard let link = phoneLink else {\n            let disk = Self.phoneFileWipeDiskForTesting',
     '        guard let link = phoneLink else {\n            if appFolder.path.count > 0 { return .done(note: nil) }\n            let disk = Self.phoneFileWipeDiskForTesting', 'manager-wipe'),
    ('N7 with the switch off a phone file that cannot be read does not stop the wipe', 'WM9', LIFE,
     '            case .unreadable(let file):\n                return .refused(',
     '            case .unreadable(let file):\n                if !file.isEmpty { return .done(note: nil) }\n                return .refused(', 'manager-wipe'),
    ('N8 with a phone link that has no key (after a reset) the wipe is refused', 'WM7', LIFE,
     '        guard let link = phoneLink else { return nil }\n        return link.canWipeNow ? nil : Self.phoneWipeFilesWords\n',
     '        guard let link = phoneLink, link.snapshot().pause == nil else { return phoneLink == nil ? nil : Self.phoneWipeFilesWords }\n        return link.canWipeNow ? nil : Self.phoneWipeFilesWords\n', 'manager-wipe'),
    ("N9 a Mind export carries the phone link's outgoing log", 'MI1', MINDEXPORT,
     '            "todos.json"\n        ] {\n            try copyItemIfExists(',
     '            "todos.json",\n            "phone-outbox.json"\n        ] {\n            try copyItemIfExists(', 'manager-mind'),
    ("N10 a Mind import replaces the phone link's pairings file", 'MI2', MINDEXPORT,
     '            "todos.json"\n        ] {\n            try restoreFile(',
     '            "todos.json",\n            "phone-link.json"\n        ] {\n            try restoreFile(', 'manager-mind'),
    ('N11 messages of phones that came with an imported Mind are held for ever', 'MI3', PERSISTENCE,
     '        releaseImportedPhoneCarriers()\n',
     '', 'manager-mind'),
    ('N12 an import with no message of a phone writes a release mark', 'MI3', LIFE,
     '        guard let newest = (messages + pendingMidTurnMessages).filter(Self.isPhoneCarrier).map(\\.timestamp).max() else { return }\n',
     '        let newest = (messages + pendingMidTurnMessages).filter(Self.isPhoneCarrier).map(\\.timestamp).max() ?? .distantPast\n', 'manager-mind'),
    ('N13 /restart goes to its exec without settling the phone link', 'XR1', CONTROL,
     '        await settlePhoneLinkBeforeExec()\n        UpgradeService.restartNow()\n    }\n\n    /// Startup counterpart',
     '        UpgradeService.restartNow()\n    }\n\n    /// Startup counterpart', 'manager-restart'),
    ('N14 the standalone /upgrade goes to its exec without settling the phone link', 'XL11', CONTROL,
     '                await settlePhoneLinkBeforeExec()\n                UpgradeService.restartNow()\n',
     '                UpgradeService.restartNow()\n', 'manager-life'),
    ("N15 the coordinated upgrade's coordinator goes to its exec without settling the phone link", 'XL11', CONTROL,
     '            await self.settlePhoneLinkBeforeExec()\n',
     '', 'manager-life'),
    ('N16 a follower of a coordinated upgrade goes to its exec without settling the phone link', 'XL11', BARRIER,
     '            await settlePhoneLinkBeforeExec()\n            UpgradeService.restartNow()\n',
     '            UpgradeService.restartNow()\n', 'manager-life'),
    ('N17 the hook before an exec leaves the relay sockets to the next image', 'XL2', LIFE,
     '        phoneSocketsMarkedAtExit += PhoneLinkService.markInternetSocketsCloseOnExec()\n',
     '', 'manager-life'),
    ("N18 a phone's text starts a turn while a restart is on its way", 'XL3', PHONE,
     '        (startupRecoveryDone || Self.phoneIntakeIgnoresStartupForTesting) && !phoneExitPending\n',
     '        (startupRecoveryDone || Self.phoneIntakeIgnoresStartupForTesting)\n', 'manager-life'),
    ("N19 /restart does not close the phone's intake on its way to the exec", 'XR1', CONTROL,
     "        // phone's text starts no turn; see `phoneIntakeIsOpen`.)\n        phoneExitPending = true\n",
     "        // phone's text starts no turn; see `phoneIntakeIsOpen`.)\n", 'manager-restart'),
    ("N20 an update's pause does not count a phone's text inside the assistant", 'XL4', BARRIER,
     '        if phoneLink?.isHandingOver == true { return "receiving a message" }\n',
     '', 'manager-life'),
    ('N21 the channel a /restart was given on is not written into the restart record', 'XR1', CONTROL,
     'kind: .restart, channel: restartCommandChannel)\n',
     'kind: .restart)\n', 'manager-restart'),
    ('N22 the carried channel is not used after the start', 'XL6', LIFE,
     '        case .telegram where carried == telegramAddress:\n            return carried\n',
     '        case .telegram where carried == telegramAddress:\n            return formerlyTelegramNoticeAddress\n', 'manager-life'),
    ('N23 a carried channel that no longer stands is used', 'XL6', LIFE,
     '        case .telegram where carried == telegramAddress:\n',
     '        case .telegram:\n', 'manager-life'),
    ('N24 the restart record gains a channel without a phone link', 'XL5', LIFE,
     "        guard phoneLink != nil else { return nil }\n        // Stage S8: a phone's command (its capture names the app chat).\n        if let phone = Self.phoneCommandChannel { return phone }\n        guard let address = replyAddress, address.kind == .telegram || address.kind == .phone else { return nil }\n",
     '        guard let address = replyAddress ?? telegramAddress, address.kind == .telegram || address.kind == .phone else { return nil }\n',
     'manager-life'),  # (S8: the anchor follows the guard split by S8; the mutation is the same)
    ('N25 /status does not say which channel is the latest', 'XL7', LIFE,
     '            if telegramAddress != nil {\n                line += " · latest channel: "',
     '            if telegramAddress == nil {\n                line += " · latest channel: "', 'manager-life'),
    ("N26 /status says nothing when the phone link's files cannot be read", 'XL7', LIFE,
     '        guard let phones = pairedPhoneEntries() else {\n            return ["Phone app: the phone link\'s files',
     '        guard let phones = pairedPhoneEntries() else {\n            if snapshot.pause != .noKey { return [] }\n            return ["Phone app: the phone link\'s files', 'manager-life'),
    ("N27 the phone app's line is not in /status", 'XL7', MODEL,
     '        for line in phoneStatusLines() { contextLine += "\\n" + line }\n',
     '', 'manager-life'),
    ('N28 doctor passes a phone link whose files cannot be read', 'XL8', LIFE,
     '        let readable = known && link == "ready"\n',
     '        let readable = known || link == "ready" || !files.isEmpty\n', 'manager-life'),
    ("N29 doctor's phone lines are made with the switch off", 'XL8', LIFE,
     '        guard enabled else { return [] }\n',
     '', 'manager-life'),
    ('N30 a service unit installed without the switch carries it', 'XL9', SERVICEUNIT,
     '        on ? "\\nEnvironment=\\"\\(PhoneExperiment.key)=1\\"" : ""\n',
     '        on || !on ? "\\nEnvironment=\\"\\(PhoneExperiment.key)=1\\"" : ""\n', 'manager-life'),
    ('N31 a service unit installed with the switch does not carry it', 'XL9', SERVICEUNIT,
     '        on ? "\\nEnvironment=\\"\\(PhoneExperiment.key)=1\\"" : ""\n',
     '        on && !on ? "\\nEnvironment=\\"\\(PhoneExperiment.key)=1\\"" : ""\n', 'manager-life'),
    ('N32 the phone key is copied to a new assistant with the other keys', 'XL10', PROFILES,
     '        KeychainHelper.llmProviderKey, ProviderProfiles.activeProfileKey, ProviderProfiles.runtimeProtocolKey,\n',
     '        KeychainHelper.phoneLinkKeyKey, KeychainHelper.llmProviderKey, ProviderProfiles.activeProfileKey, ProviderProfiles.runtimeProtocolKey,\n', 'manager-life'),
    ('N33 the final reply to a question a reset released is sent to the phones paired now', 'RQ1', MIDTURN,
     '                    if replyTo.kind == .phone, phoneTurnReplyIsReleased(run: runId, trigger: userMessage) {\n',
     '                    if replyTo.kind == .phone, phoneTurnReplyIsReleased(run: runId, trigger: userMessage), replyTo.kind != .phone {\n', 'manager-life'),
    ('N34 a mid-turn answer to a question a reset released is sent to the phones paired now', 'RQ1', CHANNELS,
     '        if let target, target.kind == .phone, phoneTurnReplyIsReleased(run: runId, trigger: activeTurnTriggerMessage) {\n',
     '        if let target, target.kind == .phone, phoneTurnReplyIsReleased(run: runId, trigger: activeTurnTriggerMessage), target.kind != .phone {\n', 'manager-life'),
    ('N35 the error reply to a question a reset released is sent to the phones paired now', 'RQ1', MIDTURN,
     '                if errorTo?.kind == .phone, phoneTurnReplyIsReleased(run: runId, trigger: userMessage) {\n',
     '                if errorTo?.kind == .phone, phoneTurnReplyIsReleased(run: runId, trigger: userMessage), errorTo == nil {\n', 'manager-life'),
    ('N36 after a reset every reply for the app chat is held back, also to a message of the new phone', 'RQ3', LIFE,
     '        return !isProtectedPhoneCarrier(question)\n',
     '        return phoneCarriersReleasedThrough != nil\n', 'manager-life'),
    ("N37 without a phone link the hook before an exec marks the process's sockets all the same", 'XL1', LIFE,
     '        guard let service = phoneLink else { return }\n        await service.settleBeforeExit(',
     '        guard let service = phoneLink else {\n            phoneSocketsMarkedAtExit += PhoneLinkService.markInternetSocketsCloseOnExec()\n            return\n        }\n        await service.settleBeforeExit(', 'manager-life'),
    # ---- stage S7, second session
    ('N38 a fifth path ends in the exec, outside the folder XL11 reads and without the hook', 'XL12', UPGRADESERVICE,
     '    @MainActor\n    static func restartNow() -> Never {\n',
     '    @MainActor\n    static func restartAgain() -> Never { restartNow() }\n\n    @MainActor\n    static func restartNow() -> Never {\n', 'manager-life'),
    ('N39 a new place replaces the process image, in a file that is not declared', 'XL12', SERVICEUNIT,
     '    static func phoneUnitLine(_ on: Bool) -> String {\n',
     '    static func again() { execv("/usr/bin/true", [nil]) }\n\n    static func phoneUnitLine(_ on: Bool) -> String {\n', 'manager-life'),
    ("N40 a wipe whose phone commit could not be confirmed goes on and deletes", 'WM10', LIFE,
     '        case .unknown:\n            return .notKnown(Self.phoneWipeNotKnownWords)',
     '        case .unknown:\n            return .done(note: Self.phoneWipeNotKnownWords)', 'manager-wipe'),
    ("N41 the wipe does not look at the phone link again before it marks the replacement", 'WM11', PERSISTENCE,
     '        if let why = await phoneLinkQuietForReplacement(timeoutSeconds: Self.phoneWipeQuietSecondsForTesting ?? 10) {\n            await restartEmailPollingAfterAbortedWipe()\n            return ["ABORTED: \\(why) — nothing was deleted; try again in a moment"]\n        }\n',
     '', 'manager-wipe'),
    ("N42 the phone link's generation is not yet on disk at the point where the process is killed (the commit comes after it)", 'KX1', PERSISTENCE,
     ('        if let hook = Self.wipeAfterPhoneCommitForTesting { await hook() }\n\n        // Past the last abort point:',
      '        switch commitPhoneWipe() {\n        case .done(let note):\n'),
     ('\n        // Past the last abort point:',
      '        if let hook = Self.wipeAfterPhoneCommitForTesting { await hook() }\n        switch commitPhoneWipe() {\n        case .done(let note):\n'),
     'manager-kill'),
    # ---- stage S7, correction round 2 (Codex round 1: R1, R2, and their siblings)
    ('N43 the mid-turn answer of a turn nobody asked for is exempt from the reset rule again (Codex R1)', 'RQ4', CHANNELS,
     '        if let target, target.kind == .phone, phoneTurnReplyIsReleased(run: runId, trigger: activeTurnTriggerMessage) {\n',
     '        if let target, target.kind == .phone, !ambientTurn, phoneTurnReplyIsReleased(run: runId, trigger: activeTurnTriggerMessage) {\n', 'manager-life'),
    ("N44 the final reply looks only at the message that started the turn", 'RQ4', MIDTURN,
     '                    if replyTo.kind == .phone, phoneTurnReplyIsReleased(run: runId, trigger: userMessage) {\n',
     '                    if replyTo.kind == .phone, phoneReplyIsReleased(question: userMessage) {\n', 'manager-life'),
    ("N45 the error reply looks only at the message that started the turn", 'RQ5', MIDTURN,
     '                if errorTo?.kind == .phone, phoneTurnReplyIsReleased(run: runId, trigger: userMessage) {\n',
     '                if errorTo?.kind == .phone, phoneReplyIsReleased(question: userMessage) {\n', 'manager-life'),
    ("N46 the mid-turn delivery does not record a phone's message that joins the turn", 'RQ4', INBOUND,
     '        // stays queued for a later boundary.)\n        guard recordJoiningPhoneQuestions(drained) else {\n',
     '        // stays queued for a later boundary.)\n        guard true else {\n', 'manager-life'),
    ("N47 the legacy mid-turn delivery does not record a phone's message that joins the turn", 'RQ4L', INBOUND,
     '        // (S7 correction round 3: as in the typed delivery.)\n        guard recordJoiningPhoneQuestions(drained) else {\n',
     '        // (S7 correction round 3: as in the typed delivery.)\n        guard true else {\n', 'manager-life'),
    ("N48 the rule reads the trigger and only the latest phone's message that joined the turn", 'RQ14', LIFE,
     '        return (turnPhoneQuestions[run] ?? []).contains { $0.sentAt <= released }\n',
     '        guard let latest = turnPhoneQuestions[run]?.last else { return false }\n        return latest.sentAt <= released\n', 'manager-batch'),
    # (S7 correction round 4: the trigger is in the record now, so this mutation holds back every reply
    # after a reset, a new phone's own question included: RQ3 is that control.)
    ("N49 any phone's message the turn answers holds the reply back, released or not", 'RQ3', LIFE,
     '        return (turnPhoneQuestions[run] ?? []).contains { $0.sentAt <= released }\n',
     '        return (turnPhoneQuestions[run] ?? []).contains { _ in true }\n', 'manager-life'),
    ("N51 the file-only wipe says failed when the pairings file cannot be read back (Codex R2)", 'LF5', SERVICE,
     '            if case .paused(.pairings) = probe.currentPhase { return .notKnown }\n',
     '            if case .paused(.pairings) = probe.currentPhase { return .failed }\n', 'host-filewipe'),
    ("N52 every read-back of the file-only wipe that is not ready is said as not known", 'LF4', SERVICE,
     '            return probe.wipeGeneration > before ? .taken(clean: false) : .failed\n',
     '            return .notKnown\n', 'host-filewipe'),
    ("N53 a host with no phone key says an outcome that is not known as refused", 'LF6', SERVICE,
     '            case .notKnown: outcome = .unknown\n',
     '            case .notKnown: outcome = .refused(.storage)\n', 'host-filewipe'),
    ("N54 with the switch off a wipe whose generation is not known says nothing was deleted", 'WM12', LIFE,
     '            case .notKnown:\n                return .notKnown(Self.phoneWipeNotKnownWords)\n',
     '            case .notKnown:\n                return .refused("the phone app\'s files could not be saved")\n', 'manager-wipe'),
    # ---- stage S7, correction rounds 3 and 4 (Codex rounds 2 and 3: R3 to R7). Round 4 moved the
    # record into one choke point (`commitTurnRecord`); N55 to N65 are re-anchored on it, N50 now removes
    # trigger membership everywhere (the one helper), N66 to N74 are new.
    ("N55 a follow-up batch with a phone's message starts its turn without committing its record first (Codex R3)", 'RQ9', MIDTURN,
     '            if Self.holdsPhoneCarrier(queued), let trigger = queued.last(where: { !willHold.contains($0.id) }) {\n',
     '            if false, let trigger = queued.last(where: { !willHold.contains($0.id) }) {\n', 'manager-batch'),
    ("N56 the queue recovered at startup starts its turn without committing its record first (Codex R3, startup)", 'RQ11', MIDTURN,
     '        if Self.holdsPhoneCarrier(uncommitted.filter { !willHold.contains($0.id) }) {\n',
     '        if false {\n', 'manager-batch'),
    ("N57 the record carried from disk drops the phone questions the marker lists (Codex R4)", 'RQ12', LIFE,
     '            var record = TurnRecord(questions: marker.phoneQuestions ?? [], unknown: marker.phoneQuestionsUnknown == true)\n',
     '            var record = TurnRecord(questions: [], unknown: marker.phoneQuestionsUnknown == true)\n', 'manager-batch'),
    ("N58 the active-turn marker does not record the phone messages", 'RQ12', LIFE,
     '        if !record.questions.isEmpty { marker.phoneQuestions = record.questions }\n',
     '', 'manager-batch'),
    ("N59 a turn that takes over an interrupted one at startup does not take what its marker recorded", 'RQ13', LIFE,
     '        var record = carried\n',
     '        var record = TurnRecord()\n', 'manager-batch'),
    ("N65 the recovered job's wake turn does not take what the interrupted turn's marker recorded", 'RQ21', LIFE,
     '        var record = carried\n',
     '        var record = TurnRecord()\n', 'manager-batch'),
    ("N60 a marker write drops what the marker it replaces recorded", 'RQ19', LIFE,
     '        var record = carried\n',
     '        var record = TurnRecord()\n', 'manager-batch'),
    ("N61 a marker that cannot be read is taken for one with no phone message", 'RQ16', LIFE,
     '            return TurnRecord(questions: [], unknown: hasPhoneEvidence)\n',
     '            return TurnRecord(questions: [], unknown: false)\n', 'manager-batch'),
    ("N62 a phone message is delivered although its record could not be saved", 'RQ15', LIFE,
     "            print(\"[ConversationManager] Phone app: the turn's record could not be saved; the messages wait for the next boundary.\")\n            return false\n",
     "            print(\"[ConversationManager] Phone app: the turn's record could not be saved; the messages wait for the next boundary.\")\n            return true\n", 'manager-batch'),
    ("N63 the rule does not read that what a turn answers is not known", 'RQ16', LIFE,
     '        if turnPhoneQuestionsUnknown.contains(run) { return true }\n',
     '', 'manager-batch'),
    ("N64 the record carried from disk forgets that what it answers is not known", 'RQ20', LIFE,
     '            var record = TurnRecord(questions: marker.phoneQuestions ?? [], unknown: marker.phoneQuestionsUnknown == true)\n',
     '            var record = TurnRecord(questions: marker.phoneQuestions ?? [], unknown: false)\n', 'manager-batch'),
    # round 4 (Codex round 3: R5, R6, R7)
    ("N50 trigger membership is lost: a turn's trigger is not among the questions it answers, at its start or when a later turn takes its marker over (Codex R5)", 'RQ22', LIFE,
     '        phoneQuestionRefs((trigger.map { [$0] } ?? []) + work)\n',
     '        phoneQuestionRefs(work)\n', 'manager-record'),
    ("N66 a follow-up batch is taken although its record could not be saved (Codex R6)", 'RQ25', MIDTURN,
     "                guard commit != .refused else {\n                    print(\"[ConversationManager] Phone app: the follow-up turn's record could not be saved; the batch stays queued\")\n",
     "                guard true else {\n                    print(\"[ConversationManager] Phone app: the follow-up turn's record could not be saved; the batch stays queued\")\n", 'manager-record'),
    ("N67 the queue recovered at startup is taken although its record could not be saved (Codex R6, startup)", 'RQ26', MIDTURN,
     '            guard commit != .refused else {\n                print("[ConversationManager] Phone app: the record of the recovered messages could not be saved; they stay queued")\n',
     '            guard true else {\n                print("[ConversationManager] Phone app: the record of the recovered messages could not be saved; they stay queued")\n', 'manager-record'),
    ("N68 a phone's message while idle is taken although its turn's record could not be saved", 'RQ33', INBOUND,
     '            if commit == .refused {\n',
     '            if false {\n', 'manager-record'),
    ("N69 ordinary startup deletes a marker that cannot be decoded before it is a durable \"not known\" record (Codex R7)", 'RQ29', MIDTURN,
     '        guard case .readable(let marker) = state else {\n            keepMarkerAsCarriedOrClear(state)\n',
     '        guard case .readable(let marker) = state else {\n            clearActiveTurnMarker()\n', 'manager-record'),
    ("N70 \"not known\" needs the switch: a phone install started with the switch off loses it (the switch-off gap)", 'RQ30', LIFE,
     '        PhoneExperiment.isEnabled() || phoneCarriersReleasedThrough != nil || !PhoneDoctor.filesOnDisk(in: appFolder).isEmpty\n',
     '        PhoneExperiment.isEnabled()\n', 'manager-record'),
    ("N71 a marker with no phone question is kept as a record (an install that never had a phone no longer behaves as shipped)", 'RQ31', LIFE,
     '        guard !record.isEmpty else {\n            switch state {\n',
     '        guard true else {\n            switch state {\n', 'manager-record'),
    ("N72 a turn whose kind has no marker writes none even when it answers a phone question (Codex R6)", 'RQ27', LIFE,
     '        guard resumable || !record.isEmpty else { return .notNeeded(record) }\n',
     '        guard resumable else { return .notNeeded(record) }\n', 'manager-record'),
    ("N73 the resume pass removes the marker a takeover could not replace (its own write failed)", 'RQ34', MIDTURN,
     '            // "not known"; removed as shipped otherwise.)\n            keepMarkerAsCarriedOrClear(state)\n',
     '            // "not known"; removed as shipped otherwise.)\n            clearActiveTurnMarker()\n', 'manager-record'),
    ("N74 a Mind import keeps a record of phone questions that refers to the conversation it replaced", 'MI4', PERSISTENCE,
     '        discardPhoneRecordAfterReplacement()\n',
     '', 'manager-mind'),
    # round 5 (Codex round 4: R8, R9)
    ("N75 a turn's cleanup deletes a marker it cannot decode on an install with phone evidence (Codex R8)", 'RQ39', MIDTURN,
     '        if hasPhoneEvidence {\n            keepMarkerAsCarriedOrClear(.unreadable)\n',
     '        if hasPhoneEvidence {\n            clearActiveTurnMarker()\n', 'manager-dispose'),
    ("N76 a turn's cleanup deletes a readable marker that names another turn (ownership not checked)", 'RQ40', MIDTURN,
     '            guard marker.triggerMessageId == triggerId else { return }\n',
     '', 'manager-dispose'),
    ("N77 with no phone evidence the resume keeps the marker it consumes (Codex R9)", 'RQ35', MIDTURN,
     '        if !hasPhoneEvidence { clearActiveTurnMarker() }\n        startActiveProcessing(for: trigger)\n',
     '        startActiveProcessing(for: trigger)\n', 'manager-dispose'),
    ("N78 with phone evidence the resume consumes the marker before its record is committed", 'RQ37', MIDTURN,
     '        if !hasPhoneEvidence { clearActiveTurnMarker() }\n        startActiveProcessing(for: trigger)\n',
     '        clearActiveTurnMarker()\n        startActiveProcessing(for: trigger)\n', 'manager-dispose'),
    ("N79 with no phone evidence the stall's re-mark keeps the start time (Codex R9)", 'RQ36', MIDTURN,
     '                                keepingStart: hasPhoneEvidence).markerOnDisk\n',
     '                                keepingStart: true).markerOnDisk\n', 'manager-dispose'),
    ("N80 with phone evidence the stall's re-mark takes a new start time", 'RQ38', MIDTURN,
     '                                keepingStart: hasPhoneEvidence).markerOnDisk\n',
     '                                keepingStart: false).markerOnDisk\n', 'manager-dispose'),    # ---- stage S8: Settings, Status and Stop from the phone (plan §3.8)
    ("N81 a phone's `state_get` is left unanswered (the host does not take it)", 'SG1', SERVICE,
     '        case .stateGet:\n            // An inquiry: no number, no record; asking twice is harmless.\n            guard item.receipts.isEmpty, let context = requestContext(of: item, in: link) else { return nil }\n',
     '        case .stateGet:\n            // An inquiry: no number, no record; asking twice is harmless.\n            guard item.receipts.isEmpty, let context = requestContext(of: item, in: link) else { return nil }\n            if item.receipts.isEmpty { return nil }\n',
     'manager-settings'),
    ("N82 `state_get` moves the latest channel (it counts as use)", 'SG2', REQUESTS,
     '        return await PhoneStateSnapshot.build(self, request: request, context: context)\n',
     '        noteUserActivity(on: context.address)\n        return await PhoneStateSnapshot.build(self, request: request, context: context)\n',
     'manager-settings'),
    ("N83 the state document carries a secret value of the store", 'SG3', SNAPSHOT,
     '            .init("your_name", .string(store[KeychainHelper.userNameKey] ?? "")),\n',
     '            .init("your_name", .string(store[KeychainHelper.openAICompatibleApiKeyKey] ?? "")),\n',
     'manager-settings'),
    ("N84 a line outside the table runs as a terminal command", 'SG5', REQUESTS,
     '        guard let entry = entries.first(where: { $0.command == word }) else { return .refused(unknownCommand) }\n',
     '        guard let entry = entries.first(where: { $0.command == word }) else { return .accepted(line) }\n',
     'manager-settings'),
    ("N85 `/spend` takes any argument (it can change limits)", 'SG5', REQUESTS,
     '        Entry(command: "/spend", bare: true, argument: nil, control: "Settings › Spending"),\n',
     '        Entry(command: "/spend", bare: true, argument: .text(100), control: "Settings › Spending"),\n',
     'manager-settings'),
    ("N86 the table word is read without regard to case", 'SG5', REQUESTS,
     '        guard let entry = entries.first(where: { $0.command == word }) else { return .refused(unknownCommand) }\n',
     '        guard let entry = entries.first(where: { $0.command == word.lowercased() }) else { return .refused(unknownCommand) }\n',
     'manager-settings'),
    ("N87 an entry of the coverage list is missing from the table (`/rotateaffinity`)", 'SG4', REQUESTS,
     '        Entry(command: "/rotateaffinity", bare: true, argument: nil, control: "Settings › Advanced › Use a fresh session identity"),\n',
     '',
     'manager-settings'),
    ("N88 no `state_changed` after a phone's settings command", 'SG9', REQUESTS,
     '        let result = Self.phoneResult(box.lines)\n        sendPhoneStateChanged()\n',
     '        let result = Self.phoneResult(box.lines)\n',
     'manager-settings'),
    ("N89 a phone's command does not count as use of the app chat", 'SG10', REQUESTS,
     '        noteUserActivity(on: context.address)\n        switch request.type {\n',
     '        switch request.type {\n',
     'manager-settings'),
    ("N90 a phone's requests run one after another (a later `stop` waits for an earlier request)", 'SG11', SERVICE,
     '            Task { @MainActor [weak self, weak carriers] in\n                let early:',
     '            Task { @MainActor [weak self, weak carriers] in\n                while (self?.requestsInFlight ?? 0) > 1 { try? await Task.sleep(nanoseconds: 50_000_000) }\n                let early:',
     'manager-settings'),
    ("N91 a request in flight does not keep the link from being quiet for a wipe", 'SG11', SERVICE,
     'waiting.isEmpty && requestsInFlight == 0) }',
     'waiting.isEmpty) }',
     'manager-settings'),
    ("N92 the phone's `stop` is not the `/stop` operation", 'SG12', REQUESTS,
     '            return await runPhoneCommandLine("/stop", context: context, deliver: deliver)\n',
     '            return await runPhoneCommandLine("/status", context: context, deliver: deliver)\n',
     'manager-settings'),
    ("N93 a `state` is sent to every paired phone, not only the one that asked", 'SG13', SERVICE,
     '              let effects = try? link.unnumbered(state, to: context.device, now: clock.now()) else {\n',
     '              let effects = try? link.devices.flatMap({ try link.unnumbered(state, to: $0.key, now: clock.now()) }) else {\n',
     'manager-settings'),
    # (Re-targeted in correction round 1: the basis is now compared twice,
    # before the page's step and at its decision point, so dropping only the
    # first comparison changes nothing observable. The comparison itself is
    # removed here: both places then accept a stale basis.)
    ("N94 a `route_set` is applied without comparing its basis with the store", 'RS1', ROUTES,
     '            guard let wanted = member.value.stringValue, let have = stored[member.name] ?? nil, LinkText.same(wanted, have) else {\n',
     '            guard let wanted = member.value.stringValue, let have = stored[member.name] ?? nil, LinkText.same(wanted, have) || true else {\n',
     'manager-routes'),
    ("N95 a `route_set` with several changes is taken (the first one)", 'RS2', ROUTES,
     '        guard named.count == 1, let change = named.first,',
     '        guard named.count >= 1, let change = named.first,',
     'manager-routes'),
    ("N96 a change saved as waiting is reported as applied", 'RS4', ROUTES,
     'code: scope.pending ? "pending" : "applied"',
     'code: "applied"',
     'manager-routes'),
    ("N97 an OpenCode model change from the phone keeps an effort the new model does not take", 'RS5', ROUTES,
     '                if let effort = current.effort, let repaired = OpenCodeGo.compatibleEffort(effort, for: value), repaired != effort {\n                    body["effort"] = repaired\n                }\n',
     '',
     'manager-routes'),
    ("N98 the menu's model change ignores the repaired OpenCode effort", 'RS5', MENUWORKFLOW,
     '            effort = wanted\n',
     '            _ = wanted\n',
     'manager-routes'),
    ("N99 a phone's OpenRouter model change skips the menu's host-pin handling", 'RS6', MENUWORKFLOW,
     '        if let orKey {\n            extra = try await openRouterPinFields(model: model, apiKey: orKey, checkpoint: checkpoint)\n        }\n',
     '        if let orKey, origin == "menu" {\n            extra = try await openRouterPinFields(model: model, apiKey: orKey, checkpoint: checkpoint)\n        }\n',
     'manager-routes'),
    # ---- stage S8, correction round 1 (Codex round 1: R1-R4 and the notes)
    ("N100 a phone's command that ends in the exec is not handed its result before the drain (Codex R1)", 'XE1', LIFE,
     '        if Self.phoneCommandChannel != nil { Self.commandCapture?.deliverBeforeExit() }\n',
     '', 'manager-exec-restart'),
    ("N101 the result of a phone's exec command is handed over only after the drain", 'XE2', LIFE,
     '        if Self.phoneCommandChannel != nil { Self.commandCapture?.deliverBeforeExit() }\n        if let hook = Self.phoneBeforeExecDrainForTesting { await hook() }\n        guard let service = phoneLink else { return }\n        await service.settleBeforeExit(drainSeconds: Self.phoneExitDrainSecondsForTesting ?? 3)\n',
     '        if let hook = Self.phoneBeforeExecDrainForTesting { await hook() }\n        guard let service = phoneLink else { return }\n        await service.settleBeforeExit(drainSeconds: Self.phoneExitDrainSecondsForTesting ?? 3)\n        if Self.phoneCommandChannel != nil { Self.commandCapture?.deliverBeforeExit() }\n',
     'manager-exec-upgrade'),
    ("N102 a request is finished twice (early delivery and return; RequestOnce gone)", 'SG7', SERVICE,
     '        guard !once.done else { return }\n        once.done = true\n        requestsInFlight -= 1\n',
     '        once.done = true\n        requestsInFlight -= 1\n', 'manager-settings'),
    ("N103 removing a phone does not revoke its requests in flight (Codex R2)", 'AU1', SERVICE,
     '        revokeRequests { device, pairing in current[device] != pairing }\n', '', 'manager-authority'),
    ("N104 stopping the link does not revoke its requests in flight", 'AU3', SERVICE,
     '        started = false\n        epoch += 1\n        revokeRequests { _, _ in true }\n',
     '        started = false\n        epoch += 1\n', 'manager-authority'),
    # (Re-targeted: the check right after the settings-token wait and the
    # command entry's own check, which a settings command passes again after
    # that wait, cover for each other, so removing either alone changes
    # nothing observable. The capture not carrying the authority removes both.)
    ("N105 a phone's command does not carry its request's authority into the command entry (both checks of a settings command skipped)", 'AU1', MIDTURN,
     '        capture.validity = validity\n', '        capture.validity = nil\n', 'manager-authority'),
    ("N106 the page's step does not carry the request's basis to its decision point (Codex R4)", 'RS11', MENUWORKFLOW,
     '            guard Self.aiState(await self.env.snapshot()) == basis else { stale = true; return }\n            try scope?.checkBasis()\n',
     '            guard Self.aiState(await self.env.snapshot()) == basis else { stale = true; return }\n', 'manager-routes2'),
    ("N107 on Sign in with ChatGPT the request's basis is not checked after the preparation (Codex R4)", 'RS13', SIWCFLOW,
     '            do { try basis(stored) } catch { return .failure(SIWCFlow.cancelledMessage) }\n', '', 'manager-routes2'),
    ("N108 ChatGPT chosen from the phone takes the legacy login's path although Sign in with ChatGPT is saved (Codex R3)", 'RS7', ROUTES,
     '            if value == "chatgpt", SIWCSelection.selectsSIWC(KeychainHelper.loadSnapshot()) {\n',
     '            if value == "chatgpt", SIWCSelection.selectsSIWC(KeychainHelper.loadSnapshot()), false {\n', 'manager-routes2'),
    ("N109 a change the page staged is not recorded for the request that made it", 'RS4', MENUWORKFLOW,
     '            if reply["state"] as? String == "pending" { box?.pending = true; scope?.markPending() }\n            return reply\n        }\n        env.subscription',
     '            if reply["state"] as? String == "pending" { box?.pending = true }\n            return reply\n        }\n        env.subscription', 'manager-routes'),
    ("N110 a Sign in with ChatGPT change saved as waiting is reported as applied", 'RS9', MENUWORKFLOWSIWC,
     '            if !applied { scope?.markPending() }\n', '', 'manager-routes2'),
    ("N111 from the phone, a name ending in \"erase\" is read as the erase option (Codex note)", 'UP1', PAIRING,
     '        if explicitErase == nil, !wholeIsAPhone,', '        if !wholeIsAPhone,', 'manager-authority'),
    ("N112 the providers section shows the legacy login's effort for ChatGPT on Sign in with ChatGPT (Codex note)", 'PV1', SNAPSHOT,
     '            let effort = profile == .chatgpt && SIWCSelection.selectsSIWC(stored) ? stored[ChatGPTRoute.siwcEffortKey]\n                : ProviderProfiles.configuredEffort(profile)\n',
     '            let effort = ProviderProfiles.configuredEffort(profile)\n', 'manager-routes2'),
    ("N113 a `state` read across a stop and recovery of the link is still answered (epoch guard gone)", 'ST1', SERVICE,
     '        guard let state, started, mine == epoch, usable(), let link = machine,\n',
     '        guard let state, started, usable(), let link = machine,\n', 'manager-authority'),
    ("N114 a `state` read across a wipe is still answered (wipe-generation guard gone)", 'ST2', SERVICE,
     '              link.wipeGeneration == context.wipeGeneration,\n', '', 'manager-authority'),
    # (Composite, as Codex round 2 noted: the device/generation guard removed
    # AND the answer fanned out to every paired device. It proves ST3 catches
    # a `state` reaching the wrong phone, not that the host guard alone is
    # needed: the link's single-recipient send also refuses a removed one.)
    ("N115 a `state` read for a phone that was removed is fanned out to every paired phone, the new pairing included (device guard gone AND single-recipient send replaced: composite)", 'ST3', SERVICE,
     '              link.devices.contains(where: { LinkText.same($0.key.hex, context.device.hex) && $0.pairingGeneration == context.pairingGeneration }),\n              let effects = try? link.unnumbered(state, to: context.device, now: clock.now()) else {\n',
     '              let effects = try? link.devices.flatMap({ try link.unnumbered(state, to: $0.key, now: clock.now()) }) else {\n', 'manager-authority'),
    ("N116 a phone's `/stop` notices are not held until its result was handed over (Codex note, SG12)", 'SG14', STOP,
     '            // Stage S8: a phone\'s captured command holds its notices until\n            // its result was handed over (no wire series asked this before).\n            if awaitingCapture { series.holdForCapture() }\n',
     '', 'manager-settings'),
    ("N117 a phone's `/stop` follow-up notices lose their destination (they go to the local default)", 'SG14', STOP,
     '        capture.followUpAddress.map { .wire($0) } ?? .local\n', '        .local\n', 'manager-settings'),
    # ---- stage S8, correction round 2 (Codex round 2: C1-C4 and the notes)
    ("N118 a route change whose barrier wait failed is saved as waiting without its caller's validity checked again (Codex C1)", 'AU6', SETTINGSWRITER,
     '                    do { try stillValid?() } catch {\n                        var r = SettingsCommitResult.refused((error as? SetupAPICore.CheckpointRevoked)?.message\n                            ?? "this action was superseded; nothing was saved")\n                        r.code = "admission"\n                        return r\n                    }\n                    return stageOrBusy(change)\n',
     '                    return stageOrBusy(change)\n', 'manager-authority2'),
    ("N119 a phone's `/upgrade` on one assistant goes on to the download after its phone was removed during the check (Codex C2)", 'XR1', CONTROL,
     '        if let phoneValidity, !phoneValidity.isValid { return }\n        for warning in trustWarnings {',
     '        for warning in trustWarnings {', 'manager-upgrade-revoked'),
    ("N120 a phone's `/upgrade` swaps in the downloaded update after its phone was removed during the download (the last decision before the swap gone)", 'XR2', UPGRADESERVICE,
     '            try await override(update)\n            try proceed()\n', '            try await override(update)\n', 'manager-upgrade-revoked'),
    ("N121 a coordinated phone `/upgrade` goes on to staging after its phone was removed during the check", 'XR3', CONTROL,
     '        if revoked() { return }\n        for w in warnings { await say(w) }', '        for w in warnings { await say(w) }', 'manager-upgrade-revoked'),
    ("N122 a coordinated phone `/upgrade` starts the coordinator after its phone was removed during the staging", 'XR4', CONTROL,
     '        guard !upgradeCancelFlag.value else { await say("✖ Update cancelled; nothing was installed."); return }\n        if revoked() { return }\n',
     '        guard !upgradeCancelFlag.value else { await say("✖ Update cancelled; nothing was installed."); return }\n', 'manager-upgrade-revoked'),
    ("N123 the coordinator's cancel points do not see a phone request whose authority ended", 'XR5', MULTI,
     '        settings.cancelRequested = { flag.value || phoneValidity.map { !$0.isValid } ?? false }\n',
     '        settings.cancelRequested = { flag.value }\n', 'manager-upgrade-revoked'),
    ("N124 a phone's stop makes its follow-up series although its authority ended during the grace (Codex C3)", 'AU9', STOP,
     '            if let validity = capture.validity, !validity.isValid { return }\n', '', 'manager-authority2'),
    ("N125 a phone's Sign in with ChatGPT activation is not bound to the route snapshot its basis was checked against (Codex C4)", 'RS14', SIWCFLOW,
     '            change.routeDigest = SettingsKeyRoles.routeDigest(stored)\n', '', 'manager-routes3'),
    ("N126 the waiting activation keeps no route snapshot either (staging path of C4)", 'RS16', SIWCFLOW,
     '            change.routeDigest = SettingsKeyRoles.routeDigest(stored)\n', '', 'manager-routes3'),
    ("N127 a route change refused after its basis moved is reported `refused`, not `stale`", 'RS14', ROUTES,
     '        if Self.checkExpect(request, current: PhoneRoute.current(), change: change) != nil { return Self.refused("stale", Self.staleLine) }\n',
     '', 'manager-routes3'),
    ("N128 a change saved as waiting is not recorded for its own request's reply text (Codex note)", 'RS17', MENUWORKFLOW,
     '            if reply["state"] as? String == "pending" { box?.pending = true; scope?.markPending() }\n            return reply\n        }\n        env.subscription',
     '            if reply["state"] as? String == "pending" { scope?.markPending() }\n            return reply\n        }\n        env.subscription', 'manager-routes3'),
    ("N129 every typed request registers its authority before its type is known (Codex note)", 'TR1', SERVICE,
     '        guard let carriers else { return nil }\n        // (Codex round 2, a note:',
     '        guard let carriers, requestContext(of: item, in: link) != nil || true else { return nil }\n        // (Codex round 2, a note:', 'manager-authority2'),
    # ---- stage S8, correction round 3 (Codex round 3: C3, the repeated stop; a note)
    ("N130 a phone's repeated stop whose authority ended at the stop's cutoff still reserves (makes) a follow-up series (Codex round 3, C3)", 'AU11', STOP,
     '            if let validity = capture.validity, !validity.isValid { return nil }\n            guard let series = runNoticeSeries(run, target: Self.captureFollowUpTarget(capture), awaitingCapture: true) else { return nil }\n',
     '            guard let series = runNoticeSeries(run, target: Self.captureFollowUpTarget(capture), awaitingCapture: true) else { return nil }\n', 'manager-authority2'),
    ("N131 the real install path swaps without its caller's last decision (the guard after download and verification gone)", 'XR7', UPGRADESERVICE,
     '        let dir = executable.deletingLastPathComponent()\n        try proceed()\n', '        let dir = executable.deletingLastPathComponent()\n', 'manager-upgrade-revoked'),
]


def run(cmd, cwd, timeout=None, env=None):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)


def build(tree, scratch):
    r = run(["swift", "build", "--build-system", "native", *LINUX_JOBS, "--scratch-path", str(scratch)], tree, timeout=3600)
    if r.returncode != 0:
        errors = [line for line in (r.stdout + r.stderr).splitlines() if "error:" in line]
        raise RuntimeError("build failed:\n" + ("\n".join(errors[:12]) or (r.stdout + r.stderr)[-3000:]))
    out = run(["swift", "build", "--build-system", "native", "--scratch-path", str(scratch), "--show-bin-path"], tree).stdout.strip()
    return Path(out) / "briglia"


def selftest(binary, workdir, group, stop_after=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("BRIGLIA_")}
    env["XDG_CONFIG_HOME"] = str(Path(workdir) / "outer-config")
    env["XDG_DATA_HOME"] = str(Path(workdir) / "outer-data")
    extra = ["--stop-after", stop_after] if stop_after else []
    return run([str(binary), COMMAND, "--only", group] + extra, workdir, timeout=900, env=env)


def pairs(old, new):
    if isinstance(old, tuple):
        assert isinstance(new, tuple) and len(old) == len(new)
        return list(zip(old, new))
    return [(old, new)]


def mutate(tree, rel, old, new):
    path = tree / rel
    text = path.read_text(encoding="utf-8")
    changed = text
    for one, other in pairs(old, new):
        if changed.count(one) != 1:
            raise RuntimeError(f"break anchor moved: {rel}: {one[:80]!r} (found {changed.count(one)})")
        changed = changed.replace(one, other)
    path.write_text(changed, encoding="utf-8")
    return text


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep-build")
    ap.add_argument("--only")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--check-anchors", action="store_true")
    args = ap.parse_args()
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
    wanted = [b for b in BREAKS if not args.only or b[0].split()[0] in args.only.split(",")]
    work = Path(tempfile.mkdtemp(prefix="briglia-channelbreak-"))
    tree = work / "tree"
    tree.mkdir()
    for name in ("Package.swift", "Package.resolved"):
        shutil.copy2(ROOT / name, tree / name)
    shutil.copytree(ROOT / "TelegramConcierge", tree / "TelegramConcierge")
    shutil.copytree(ROOT / "BrigliaLink", tree / "BrigliaLink")
    scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = executed = 0
    try:
        binary = build(tree, scratch)
        for group in sorted({b[5] for b in wanted}):
            r = selftest(binary, work, group)
            ok = r.returncode == 0
            print(("✔" if ok else "✖") + f" positive control: the unmodified copy passes {COMMAND} --only {group}", flush=True)
            if not ok:
                print((r.stdout + r.stderr)[-3000:])
                return 1
        for label, check, rel, old, new, group in wanted:
            original = mutate(tree, rel, old, new)
            try:
                binary = build(tree, scratch)
                try:
                    r = selftest(binary, work, group, stop_after=check)
                except subprocess.TimeoutExpired:
                    print(f"✖ {label}: the selftest hung (timeout)", flush=True)
                    failures += 1
                    executed += 1
                    continue
                out = r.stdout + r.stderr
                named = any(line.startswith("✖ " + check + " ") for line in out.splitlines())
                executed += 1
                if r.returncode != 0 and named:
                    print(f"✔ caught: {label}  [{check}]", flush=True)
                else:
                    failures += 1
                    print(f"✖ NOT caught: {label}  [{check}] (exit {r.returncode}, named check failed: {named})", flush=True)
                    if args.verbose:
                        print(out[-2500:])
            except RuntimeError as e:
                failures += 1
                executed += 1
                print(f"✖ {label}: {str(e)[:1500]}", flush=True)
            finally:
                (tree / rel).write_text(original, encoding="utf-8")
        print(f"\n{executed - failures}/{executed} deliberate breaks caught", flush=True)
        return 1 if failures else 0
    finally:
        if not args.keep_build:
            shutil.rmtree(work, ignore_errors=True)
        else:
            shutil.rmtree(tree, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
