#!/usr/bin/env python3
"""Deliberate breaks for the phone channel inside the assistant (stages S5a, S5b, S6, S7, S8, S9a, S9b, S10 and S11).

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

sys.path.insert(0, str(Path(__file__).resolve().parent))
import break_matcher  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
LINUX_JOBS = ["-j", "2"] if sys.platform.startswith("linux") else []
S = "TelegramConcierge/Services/"
SERVICE = S + "PhoneLink/PhoneLinkService.swift"
PHONE = S + "ConversationManager+Phone.swift"
STOP = S + "ConversationManager+Stop.swift"
MIDTURN = S + "ConversationManager+MidTurn.swift"
TELEGRAM_MENU = "TelegramConcierge/Services/TelegramCommandMenu.swift"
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
EXECUTOR = S + "ConversationManager+UpgradeExecution.swift"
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
DELIVERYFILE = S + "PhoneLink/PhoneDelivery.swift"
DELIVERYCM = S + "ConversationManager+PhoneDelivery.swift"
KEYS = "TelegramConcierge/CLI/Menu/PhoneKeys.swift"
MENUENV = "TelegramConcierge/CLI/Menu/MenuEnvironment.swift"
SIGNIN = "TelegramConcierge/CLI/Menu/PhoneSignIn.swift"
# Stage S10 (files and voice).
BLOBT = "TelegramConcierge/Services/PhoneLink/BlobTransport.swift"
BLOSSOM = "TelegramConcierge/Services/PhoneLink/BlossomClient.swift"
BLOBS = "TelegramConcierge/Services/PhoneLink/PhoneBlobs.swift"
# (S11 round 1, R2) The lines `unpair` runs between the link's unpair and `run(effects)`.
KEEPFORREMOVAL = ("            // (Codex S11 rounds 1 and 2, R2) The removed phone may still use\n"
                  "            // any address kept now: `upkeepRelays` keeps every kept address\n"
                  "            // as a farewell address for as long as a removed phone is still\n"
                  "            // told (from the link's removal records, at every pass).\n")  # (S11 round 2: the call is gone)
PFILES = "TelegramConcierge/Services/ConversationManager+PhoneFiles.swift"
CHANNELTEST = "TelegramConcierge/CLI/PhoneChannelSelftest.swift"
SIWCCM = S + "ConversationManager+SIWC.swift"
PLANSTATE = S + "SIWC/SIWCPlanState.swift"
WRITERSIWC = S + "Settings/SettingsWriter+SIWC.swift"
DELIVERY = S + "PhoneLink/PhoneDelivery.swift"
MDELIV = S + "ConversationManager+PhoneDelivery.swift"
PHONELINKLIB = "BrigliaLink/Sources/BrigliaLink/PhoneLink.swift"
MEMBERSHIP = S + "PhoneLink/PhoneMembership.swift"
PICKERSERVICE = "TelegramConcierge/CLI/PickerService.swift"
LIFECYCLE = "TelegramConcierge/CLI/AssistantLifecycle.swift"
PHONEASSISTANTS = S + "ConversationManager+PhoneAssistants.swift"
CHANGEJOURNAL = "TelegramConcierge/CLI/AssistantLifecycle+Journal.swift"
COMMAND = "__phone-channel-selftest"

ENTRY = "        guard started else { return .refused(.stopped) }\n        guard usable(), var link = machine else { return .refused(.filesNotKnown) }\n"
BARE = "        guard usable(), var link = machine else { return .refused(.filesNotKnown) }\n"

# (label, the check that must fail, file, old, new, group)
SUBMIT_SOCKET = "TelegramConcierge/CLI/AppChatSocketServer.swift"
CHATARCHIVE = "TelegramConcierge/CLI/AppChatArchive.swift"
BREAKS = [
    ("MC01 a concurrent recording asks the provider twice", "TR1", SUBMIT_SOCKET,
     "            transcriptions[request.id] = pending\n", "", "manager-submit"),
    ("MC02 the reply can escape before the recording has a transcript on disk", "TR2", SUBMIT_SOCKET,
     "                    try PrivateStorage.writeAtomically(JSONEncoder().encode(saved), to: request.sidecar, mode: 0o600)\n",
     "                    client.sendChat(result.event(ref: request.ref, id: id))\n"
     '                    Self.submitCheckpointForTesting?("transcript-replied")\n'
     "                    try PrivateStorage.writeAtomically(JSONEncoder().encode(saved), to: request.sidecar, mode: 0o600)\n", "manager-submit"),
    ("MC03 a sent file caption reaches the model", "CH2", S + "RoomConversation.swift",
     "        guard !original.sentFilesOnly else { return nil }\n        var copy = original\n",
     "        guard !original.sentFilesOnly else { return nil }\n        var copy = original\n"
     "        copy.content += original.sentFiles?.first?.caption ?? \"\"\n", "manager-submit"),
    ("MC04 the wipe leaves outgoing documents on disk", "CH3", PERSISTENCE,
     '        removeAndRecreate(documentsDirectory, label: "documents directory")\n', "", "manager-submit"),
    ("MC05 the phone reply notifies the Mac", "CH1", CHANNELS,
     "        submissionRun == run || destination == nil\n",
     "        submissionRun == run || destination == nil || destination?.kind == .phone\n", "manager-submit"),
    ("MC06 a paid transcript is dropped while the assistant closes", "TR6", SUBMIT_SOCKET,
     "                if self.transcriptionRefusal(request, manager) == .replaced { return .refused(.replaced, charged: true) }\n",
     "                if let reason = self.transcriptionRefusal(request, manager) { return .refused(reason, charged: true) }\n", "manager-submit"),
    ("SM01 the cut comes earlier", "SM1", PERSISTENCE,
     "splitByUTF16(text, limit: maxAssistantMessageChars - Self.continuationNoticeReserve)", "splitByUTF16(text, limit: maxAssistantMessageChars - Self.continuationNoticeReserve - 1)", "manager-settings"),
    ("SM02 an old button brings another part", "SM7", PERSISTENCE,
     "        if let left, !continuationIsCurrent(left) {\n", "        if let left, !continuationIsCurrent(left), pendingContinuationText == nil {\n", "manager-settings"),
    ("SM03 a phone gets the part as the command's own lines", "SM6", PERSISTENCE,
     "            await PhoneDelivery.$answeringPhone.withValue(true) { try? await sendText(visible, to: phone.address) }\n",
     "            _ = phone\n            try? await sendText(visible)\n", "manager-settings"),
    ("SM04 a refused phone is told it worked", "SM5", PERSISTENCE,
     '            if phone != nil { Self.phoneUpgradeCode("busy") }\n', "", "manager-settings"),
    ("SM05 Telegram still shows the command", "SM2", TELEGRAM_MENU,
     "        return (cut.visible + ", "        return (text + ", "manager-settings"),
    ("SU01 two connections can both copy the same submission", "SU1", SUBMIT_SOCKET,
     "                submissions[uuid] = pending\n", "", "manager-submit"),
    ("SU02 the published archive is ignored", "SU2", SUBMIT_SOCKET,
     "        if archived { return .already(.conversation) }\n", "", "manager-submit"),
    ("SU03 a failed transfer drops a queued submission", "SU3", MIDTURN,
     "            if !saved, Self.holdsSavedCarrier(queued) {\n", "            if false {\n", "manager-submit"),
    ("SU04 phone coverage is enough after a failed submit marker", "SU4", LIFE,
     "        if includesSubmission { return .refused }\n", "", "manager-submit"),
    ("SU05 the destination is checked only before copying", "SU5", SUBMIT_SOCKET,
     "        if let reason = submissionRefusal(request, manager) {\n            copies.discard()\n            return .failed(reason)\n        }\n",
     "", "manager-submit"),
    ("SU06 an uncertain write loses its files", "SU6", SUBMIT_SOCKET,
     "        case .failed(.unknown, _), .stored, .already: break\n", "        case .stored, .already: break\n", "manager-submit"),
    ("SU07 a message that leaves the queue alone keeps showing as waiting", "SU10", SUBMIT_SOCKET,
     "        if !taken.isEmpty {\n", "        if !taken.isEmpty && pending.isEmpty {\n", "manager-submit"),
    ("SU08 an old client reads its own message before the ack", "SU8", SUBMIT_SOCKET,
     "        legacySends += 1\n        defer { legacySends -= 1 }\n", "", "manager-submit"),
    ("SU09 the archive's to-do list alone stops the chat", "SU8", CHATARCHIVE,
     """        "pending_chunks.json", "pending_meta_summaries.json",""", """        "pending_meta_summaries.json",""", "manager-submit"),
    ("SU10 a lost archive index looks like an empty archive", "SU8", CHATARCHIVE,
     "            guard messages.allSatisfy({ known.contains($0.id) }) else { throw AppChatWire.Refusal.unavailable }\n", "", "manager-submit"),
    # ---- admission: stop() is a barrier
    ("H1 a send after stop() is not said as stopped", "CS1", SERVICE,
     ENTRY + "        let before = counters(link)\n", BARE + "        let before = counters(link)\n", "host-stop"),
    ("H2 an unpairing after stop() is not said as stopped", "CS1", SERVICE,
     ENTRY + "        if link.delegatedAssociations.contains(where: { $0.device == device }),\n", BARE + "        if link.delegatedAssociations.contains(where: { $0.device == device }),\n", "host-stop"),
    ("H3 a wipe after stop() is not said as stopped", "CS1", SERVICE,
     "    func wipe() -> PhoneLinkOutcome {\n        let decision = self.authority\n        decision?.begin()\n        defer { decision?.end() }\n        guard started else { return .refused(.stopped) }\n", "    func wipe() -> PhoneLinkOutcome {\n        let decision = self.authority\n        decision?.begin()\n        defer { decision?.end() }\n", "host-stop"),
    ("H4 a tick after stop() recovers the link", "CS2", SERVICE,
     "        ticks += 1\n        guard started else { return }\n", "        ticks += 1\n", "host-stop"),
    ("H5 stop() does not mark the instance stopped", "CS2", SERVICE,
     "        grantTransition?.revoke()\n        started = false\n", "        grantTransition?.revoke()\n", "host-stop"),
    ("H6 the channel throws for a refusal no later try can change", "CS1", SERVICE,
     "        } catch {\n            refusedSends += 1\n        }\n", "        } catch {\n            refusedSends += 1\n            throw error\n        }\n", "host-stop"),
    ("H38 a pairing offer after stop() is not said as stopped", "CS1", SERVICE,
     "        guard started else { return .failure(.stopped) }\n        guard relays.allSatisfy", "        guard relays.allSatisfy", "host-stop"),
    ("H39 stop() does not end the relay set in its own step", "CS2", SERVICE,
     "        let pump = self.pump\n        retire()\n        await ending?.stop()\n", "        let pump = self.pump\n        await ending?.stop()\n", "host-stop"),
    ("H7 a start while running keeps the former relay set", "CS4", SERVICE,
     "    private func revive() -> AssistantLink? {\n        retire()\n", "    private func revive() -> AssistantLink? {\n", "host-stop"),
    ("H8 a start while running keeps the former ticker", "CS4", SERVICE,
     "    private func startTicker() {\n        ticker?.cancel()\n        ticker = nil\n", "    private func startTicker() {\n", "host-stop"),
    # ---- acknowledgement after durability, the drain
    ("H9 the receipt is settled before the carrier is saved", "CX3", SERVICE,
     "            let saved = await carriers.savePhoneCarrierReportingFirst(id: carrierID, text: text, itemID: item.itemID, device: item.device.hex)\n",
     "            let saved = (outcome: CarrierOutcome.saved(.message), first: false)\n            Task { _ = await carriers.savePhoneCarrier(id: carrierID, text: text) }\n", "host-exchange"),
    ("H10 the channel takes another chat id", "CX6", SERVICE,
     "            guard chatId == Self.chatId else { throw PhoneLinkRefusal.address }\n", "", "host-exchange"),
    ("H11 a link with no key says it has receipts to ask about", "CX1", SERVICE,
     "    var hasReceipts: Bool { started && pause != .noKey }\n", "    var hasReceipts: Bool { started }\n", "host-exchange"),
    # H12 retired in stage S11, its number reserved: it answered "done" on the path that settles a
    # request no stage handles as `unsupported`. Since S11 every typed request has a handler
    # (`push_register` was the last), so that path is reached by no request a phone can send, and
    # CX8 now checks `push_register`'s own result.
    # ---- lazy start, what cannot be read
    ("H13 relays are dialled with nothing paired", "CL1", SERVICE,
     "        guard enrollmentRelays != nil || hasSomethingToHear(link) else { return }\n", "", "host-lazy"),  # (S11: the anchor follows the dialled list)
    ("H14 a key that cannot be read is no key", "CL3", SERVICE,
     "        case .unreadable:\n            pause = .keyUnreadable\n", "        case .unreadable:\n            pause = .noKey\n", "host-lazy"),
    ("H15 relay addresses that cannot be read are no relays", "CL5", SERVICE,
     "        case .unreadable: return nil\n        case .value(let list): return list\n", "        case .unreadable: return []\n        case .value(let list): return list\n", "host-lazy"),
    ("H16 the gate is clear while the files are not known", "CL3", SERVICE,
     "        guard usable(), let link = machine else { return .unknown }\n", "        guard usable(), let link = machine else { return .clear }\n", "host-lazy"),
    # ---- three outcomes
    ("H17 a failed send is refused whatever the file says", "CF2", SERVICE,
     "            guard wasWritten(since: before, in: recovered) else { return .refused(.storage) }\n", "            return .refused(.storage)\n", "host-failures"),  # (S11 round 2: the read-back is a guard now)
    ("H18 a send that is not known is said as refused", "CF3", SERVICE,
     "                if keepUndetermined { undetermined = (text, role, only, before, scope, typedOn, supervised, devices) }\n                return .unknown\n", "                return .refused(.storage)\n", "host-failures"),  # (S9b round 1: the anchor follows `keepUndetermined`; S11: `supervised`; S11 round 1: `devices`)
    ("H19 a send while the files are not known reaches the link", "CF4", SERVICE,
     BARE + "        let before = counters(link)\n", "        guard var link = machine else { return .refused(.filesNotKnown) }\n        let before = counters(link)\n", "host-failures"),
    ("H20 an unknown send is posted again although it was written", "CF5", SERVICE,
     "        if !wasWritten(since: pending.counters, in: link) {\n            held.insert(", "        if lostSends >= 0 {\n            held.insert(", "host-failures"),
    ("H21 an unknown send that was not written is dropped", "CF7", SERVICE,
     "        if !wasWritten(since: pending.counters, in: link) {\n            held.insert(", "        if lostSends < 0 {\n            held.insert(", "host-failures"),
    ("H36 a send refused while the files are not known is dropped", "CB10", SERVICE,
     "        case .refused(.filesNotKnown), .refused(.storage):\n            keep(Kept(text: text, role: role, only: only, scope: scope, supervised: supervised))\n        case .refused(let why):",
     "        case .refused(.filesNotKnown), .refused(.storage):\n            recoverSoon = true\n        case .refused(let why):", "host-kept"),  # (S11: `supervised`)
    ("H37 what the host kept is never posted", "CF5", SERVICE,
     "        while usable(), index < held.count, let link = machine {\n", "        while usable(), index < held.count, lostSends < 0, let link = machine {\n", "host-failures"),
    ("H22 a failed save in a call does not end the transport", "CF8", SERVICE,
     "        epoch += 1\n        revokeRequests { _, _ in true }\n        intake = LinkIntake()\n        retire()\n    }\n", "        epoch += 1\n        revokeRequests { _, _ in true }\n        intake = LinkIntake()\n    }\n", "host-failures"),
    ("H23 a failed unpairing is refused whatever the file says", "CF11", SERVICE,
     "            return recovered.devices.contains { LinkText.same($0.key.hex, device.hex) } ? .refused(.storage) : .taken\n",
     "            return .refused(.storage)\n", "host-failures"),
    ("H24 the link's own refusal of an unpairing is taken for a failed save", "CF12", SERVICE,
     "            let effects = try link.unpair(device, erase: erase, now: clock.now())\n            machine = link\n" + KEEPFORREMOVAL + "            run(effects)\n            return .taken\n        } catch {\n            machine = link\n            guard disk.failedSaves != failuresSeen else { return .refused(.link(error as? LinkFailure ?? .notReady)) }\n",
     "            let effects = try link.unpair(device, erase: erase, now: clock.now())\n            machine = link\n" + KEEPFORREMOVAL + "            run(effects)\n            return .taken\n        } catch {\n            machine = link\n", "host-failures"),  # (S11 round 1: `keepForRemoval` before `run`)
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
     "                suspendIfUnknown()\n                return false\n            }\n        }\n        guard begun else { return }\n        let reply = await carriers.takePhoneSignIn(text)\n",
     "                suspendIfUnknown()\n                return true\n            }\n        }\n        guard begun else { return }\n        let reply = await carriers.takePhoneSignIn(text)\n", "host-resume"),
    ("H34 an effect is not recorded as begun before it runs", "CI3", SERVICE,
     "                try link.beginEffect(item)\n                machine = link\n                return admitted(item, epoch: mine, claim: true)\n", "                if lostSends < 0 { try link.beginEffect(item) }\n                machine = link\n                return admitted(item, epoch: mine, claim: true)\n", "host-resume"),
    ("H35 an effect that returns into another link posts its reply", "CI4", SERVICE,
     "        guard started, mine == epoch, usable(), var after = machine else {\n            recoverSoon = true\n            return\n        }\n",
     "        guard started, usable(), var after = machine else {\n            recoverSoon = true\n            return\n        }\n", "host-resume"),
    # ---- what a retired set delivers; what the host kept, at a stop
    ("H51 what a retired relay set still delivers is handled", "CD1", SERVICE,
     "        guard let set, set === source else {\n            retiredDeliveries += 1\n            noteUnopened(event)\n            return\n        }\n", "        guard let set else { return }\n", "host-retired"),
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
     "            guard before.devices.isEmpty, before.delegatedAssociations.isEmpty else { return .failure(.relays) }\n", "", "host-offer"),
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
     "            return .bytes(bytes)\n        case .unreadable: return .unreadable\n",
     "            return .bytes(bytes)\n        case .unreadable: return .absent\n", "host-files"),
    # ---- the manager: the carrier, the lookup
    ("M1 a phone's text is accepted without a saved carrier", "CE2", PHONE,
     "InboundItem(message: message, requireSavedCarrier: true)", "InboundItem(message: message, requireSavedCarrier: false)", "manager-exchange"),
    ("M2 the message's id is not the carrier's", "CE6", PHONE,
     "        let message = Message(id: carrier, role: .user, content: text, timestamp: phoneCarrierStamp(), originChannel: PhoneLinkService.address)\n",
     "        let message = Message(role: .user, content: text, timestamp: phoneCarrierStamp(), originChannel: PhoneLinkService.address)\n", "manager-exchange"),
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
     "            if commit == .refused {\n                if Self.isPhoneCarrier(userMessage) { phoneLink?.noteMarkerFailure() }\n",
     "            if commit == .refused {\n                inboundDurabilityFailure = true\n", "manager-gate"),
    # (S10, after chain d7fa7860) A phone's text reaches the four-argument carrier path in PhoneFiles,
    # which carries the same guard as the two-argument path it calls when no file waits: for such a
    # text each guard masks the other, and CG9 sees neither removal. M18/M23 aim at the four-argument
    # guard and are judged where only it acts: a text whose file waits (FN23, FN22). The two-argument
    # guard is covered by N246/N247 (RL3, RL7).
    ("M18 the phone's intake has no guard during a memory replacement", "FN23", PFILES,
     "        guard !admissionPaused, !isRestoringMind else { return (.uncertain, false) }\n", "", "manager-files-in"),
    ("M23 the phone's intake has no guard during an update pause", "FN22", PFILES,
     "        guard !admissionPaused, !isRestoringMind else { return (.uncertain, false) }\n", "        guard !isRestoringMind else { return (.uncertain, false) }\n", "manager-files-in"),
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
     "            guard let recovered = revive() else {\n                if keepUndetermined { undetermined = (text, role, only, before, scope, typedOn, supervised, devices) }\n",
     "            let early = revive()\n            flush()\n            guard early != nil, let recovered = machine else {\n                if keepUndetermined { undetermined = (text, role, only, before, scope, typedOn, supervised, devices) }\n", "host-kept"),  # (S11: `supervised`)  # (S9b round 1: the anchor follows `keepUndetermined`)
    ("H54 a tick of a usable host does not write what is kept", "CB2", SERVICE,
     "        // (What a recovery inside `post`, `unpair` or `wipe` left kept.)\n        flush()\n", "", "host-kept"),
    ("H55 what is kept is not tried before a new text", "CB3", SERVICE,
     "        let clear = !hasKept || flush()\n", "        let clear = !hasKept\n", "host-kept"),  # (S9b round 1: `deliver`'s line; `sendBoundNotice` has the same line)
    ("H56 a new text does not join what is kept: it overtakes it", "CB4", SERVICE,
     "        if hasKept || waits {\n", "        if waits {\n", "host-kept"),  # (S11: `supervised`)
    ("H57 a text kept before a wipe is written after it", "CB5", SERVICE,
     "            guard scope.wipe == link.wipeGeneration else {\n                outdatedSends += 1\n                continue\n            }\n", "", "host-kept"),
    ("H58 a text kept before a wipe that is not known is written after it", "CB7", SERVICE,
     "            guard scope.wipe == link.wipeGeneration else {\n                outdatedSends += 1\n                continue\n            }\n", "", "host-kept"),
    ("H59 a kept text is dropped although the wipe failed before its write", "CB6", SERVICE,
     "            guard scope.wipe == link.wipeGeneration else {\n", "            guard scope.wipe == link.wipeGeneration, lostSends < 0 else {\n", "host-kept"),
    ("H60 a kept text is dropped although the unknown wipe was not taken", "CB8", SERVICE,
     "            guard scope.wipe == link.wipeGeneration else {\n", "            guard scope.wipe == link.wipeGeneration, lostSends < 0 else {\n", "host-kept"),
    ("H61 a text kept for every phone is written for a phone paired since", "CB9", SERVICE,
     "            } else if meant.count != paired.count + unchecked.count {\n", "            } else if meant.count != paired.count + unchecked.count, lostSends < 0 {\n", "host-kept"),
    ("H62 a text kept while the files were not known never learns what it is for", "CF5", SERVICE,
     "        for index in held.indices where held[index].scope == nil { held[index].scope = scope }\n", "", "host-failures"),
    ("H52 a new process forgets the receipts (their file is read as absent)", "CP2", STORE,
     "            if file == .pairings { observer?.observed(bytes) }\n            return .bytes(bytes)\n", "            if file == .pairings { observer?.observed(bytes) }\n            return file == .receipts ? .absent : .bytes(bytes)\n", "host-crash"),
    # ---- S5a round 2: custody of the queue file (R1), the transfers of the queue into history (R2)
    ("M24 a phone's text is written to the queue while the file holds what memory does not", "CQ5", INBOUND,
     "            if item.requireSavedCarrier, !queueFileIsInCustody() {\n                transport.notDurablyAccepted()\n                return .saveUncertain\n            }\n", "", "manager-custody"),
    ("M25 before the startup pass the queue file is replaced from memory whatever it holds", "CQ3", MIDTURN,
     "        if midTurnQueueFileLeadsMemory, !earlierQueuePhoneCarriersAreInCustody() { return false }\n", "", "manager-custody"),
    ("M26 both guards of the queue file are gone (Codex's R1 as it was)", "CQ1", INBOUND,
     "            if item.requireSavedCarrier, !queueFileIsInCustody() {\n                transport.notDurablyAccepted()\n                return .saveUncertain\n            }\n",
     "            if item.requireSavedCarrier { midTurnQueueFileLeadsMemory = false }\n", "manager-custody"),
    ("M33 the guard before the startup pass also refuses a queue with Telegram messages only", "CQ4", PHONE,
     "        return onDisk.allSatisfy { !Self.requiresSavedTransfer($0) || queued.contains($0.id) || lastSavedMessageIDs.contains($0.id) }\n",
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
     "            if !saved, Self.holdsSavedCarrier(queued) {\n                pendingMidTurnMessages = queued + pendingMidTurnMessages\n                return\n            }\n", "", "manager-custody"),
    ("M30 the follow-up drain keeps a Telegram-only batch too", "CQ8", MIDTURN,
     "            if !saved, Self.holdsSavedCarrier(queued) {\n", "            if !saved {\n", "manager-custody"),
    ("M28 the legacy drain delivers a batch with a phone's message on a failed history save", "CQ9", INBOUND,
     "        if !saved, Self.holdsSavedCarrier(drained) {\n            pendingMidTurnMessages = drained + pendingMidTurnMessages\n            return false\n        }\n", "", "manager-custody"),
    ("M31 the legacy drain keeps a Telegram-only batch too", "CQ10", INBOUND,
     "        if !saved, Self.holdsSavedCarrier(drained) {\n", "        if !saved {\n", "manager-custody"),
    ("M29 the startup pass starts a turn on a phone's message that was not saved", "CQ11", MIDTURN,
     "            if Self.holdsSavedCarrier(uncommitted) {\n                hydrateHeldQueueFromDisk()\n                return\n            }\n", "", "manager-custody"),
    ("M32 the startup pass keeps a Telegram-only queue too", "CQ13", MIDTURN,
     "            if Self.holdsSavedCarrier(uncommitted) {\n", "            if !uncommitted.isEmpty {\n", "manager-custody"),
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
     "            return link.delegatedAssociations.isEmpty ? .none : .notKnown\n", "            return .paired\n", "manager-rule"),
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
     "        await sendUpdateAnnouncement(text, to: formerlyTelegramNoticeAddress)\n", "        await sendUpdateAnnouncement(text, to: telegramAddress)\n", "manager-matrix"),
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
     "        case .startedTurn(saved: true), .queuedForRunningTurn(saved: true), .heldUntilHistoryLoads,\n             .answeredInSetupMode(saved: true):\n            noteUserActivity(on: PhoneLinkService.address)\n",
     "        case .startedTurn(saved: true), .queuedForRunningTurn(saved: true), .heldUntilHistoryLoads,\n             .answeredInSetupMode(saved: true):\n            break\n", "manager-latest"),
    ("R22 a text that is already stored (a resend) counts as use", "RL2", PHONE,
     "        case .startedTurn(saved: true), .queuedForRunningTurn(saved: true), .heldUntilHistoryLoads,\n             .answeredInSetupMode(saved: true):\n            noteUserActivity",
     "        case .startedTurn(saved: true), .queuedForRunningTurn(saved: true), .heldUntilHistoryLoads,\n             .answeredInSetupMode(saved: true), .alreadyStored:\n            noteUserActivity", "manager-latest"),
    ("R23 a text counts as use before it is known whether it was taken", "RL3", PHONE,
     "        let acceptance = await acceptInbound(", "        noteUserActivity(on: PhoneLinkService.address)\n        let acceptance = await acceptInbound(", "manager-latest"),
    ("R24 a text that joins a running turn does not count as use", "RL4", PHONE,
     "        case .startedTurn(saved: true), .queuedForRunningTurn(saved: true), .heldUntilHistoryLoads,\n             .answeredInSetupMode(saved: true):\n            noteUserActivity",
     "        case .startedTurn(saved: true), .heldUntilHistoryLoads,\n             .answeredInSetupMode(saved: true):\n            noteUserActivity", "manager-latest"),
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
     "                             supervised: pending.supervised, devices: pending.devices), at: 0)\n",
     "                             supervised: pending.supervised, devices: pending.devices), at: 0)\n            if held.count > Self.maximumHeldSends { held.removeLast(); lostSends += 1 }\n", "host-reach"),  # (S11: the insert carries `supervised` on a second line)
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
     "            } else if meant.count != paired.count + unchecked.count {\n", "            } else if false {\n", "host-removal"),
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
     "        guard started else { return .refused(.stopped) }\n        UpgradeAuthority.publication.lock()\n        defer { UpgradeAuthority.publication.unlock() }\n        guard !draining, waiting.isEmpty else { return .refused(.busy) }\n        let heldLock: ProfileFileLock?\n", "        UpgradeAuthority.publication.lock()\n        defer { UpgradeAuthority.publication.unlock() }\n        guard !draining, waiting.isEmpty else { return .refused(.busy) }\n        let heldLock: ProfileFileLock?\n", "host-reset"),
    ("P16 a new code names the default relay addresses while a phone is paired", "PG8", SERVICE,
     "        if pause == nil, filesKnown, let link = machine, !link.devices.isEmpty || !link.delegatedAssociations.isEmpty || custom, let saved = relayAddresses(), !saved.isEmpty {\n            relays = saved\n        }\n",
     "", "host-pairing"),  # (S11: or the user's own list)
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
     "        case .phones, .telefoni, .unpair: return phone() ? command : nil\n", "        case .phones, .telefoni, .unpair: return command\n", "off"),
    # (PHONE_MENU_DEFAULT_ON_PLAN §3.3: the card is always shown now; the bug is a card that asks for the pairing
    # status while the running assistant has the app off.)
    ("P28 with the switch off the menu page asks the phone surface for its status", "CO7", MENUPHONE,
     "        if runningOn {\n            out = (remote([\"action\": \"status\"])[\"status\"] as? [String: Any]) ?? [:]\n",
     "        if true {\n            out = (remote([\"action\": \"status\"])[\"status\"] as? [String: Any]) ?? [:]\n", "off"),
    ("P29 with the switch off the status of the phone surface is filled in", "CO6", PAIRING,
     "        var out: [String: Any] = [\"available\": PhoneExperiment.isEnabled()]\n        guard PhoneExperiment.isEnabled() else { return out }\n",
     "        var out: [String: Any] = [\"available\": PhoneExperiment.isEnabled()]\n", "off"),
    ("P30 a laboratory relay list is read with the switch off", "CO7", PAIRING,
     "        guard PhoneExperiment.forcedOn(environment), let raw = environment[\"BRIGLIA_PHONE_LAB_RELAYS\"] else { return [] }\n",
     "        guard let raw = environment[\"BRIGLIA_PHONE_LAB_RELAYS\"] else { return [] }\n", "off"),
    ("P31 a laboratory relay list may name a relay that is not on this machine", "CO7", PAIRING,
     "            .filter { (try? RelayEndpoint(loopback: $0)) != nil }\n", "            .filter { RelayAddress($0) != nil }\n", "off"),
    ("P32 the page keeps showing a code after a phone used it", "ME4", MENUPHONE,
     "                phoneCode = nil\n                out[\"just_paired\"] = joined\n", "                out[\"just_paired\"] = joined\n", "menu-phone"),
    ("P33 the page's Remove and erase reaches the assistant as a plain removal", "ME7", MENUPHONE,
     "            let reply = try change([\"action\": \"unpair\", \"pairing\": str(body, \"pairing\"), \"erase\": erase])\n",
     "            let reply = try change([\"action\": \"unpair\", \"pairing\": str(body, \"pairing\"), \"erase\": false])\n", "menu-phone"),
    ("P34 a menu opened while Briglia is stopped shows no card", "ME2", MENUPHONE,
     "            return [\"running\": false, \"saved\": savedBlock, \"unit_forces_on\": env.phone.unitForcesOn()]\n",
     "            return nil\n", "menu-phone"),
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
     "        giveChoiceHints()\n        unplugIfIdle()\n", "        giveChoiceHints()\n", "host-pairing2"),  # (The anchor follows the hints to the phones.)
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
     "        guard PhoneExperiment.isEnabled() else {\n            if request[\"action\"] as? String == \"unpair_checked\" { return Self.uncheckedPhoneOff() }\n            return [\"ok\": false, \"message\": Self.phoneAppOffText]\n        }\n", "", "off"),
    ("P49 the admission guard does not look at the switch", "CO8", PAIRING,
     "        guard PhoneExperiment.isEnabled() else {\n            return PhoneSurfaceRefusal(code: \"unavailable\", text: Self.phoneAppOffText)\n        }\n        if isRestoringMind", "        if isRestoringMind", "off"),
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
     "            guard started, mine == epoch, usable(), var link = machine else {\n                recoverSoon = true\n                continue\n            }\n            // An independent phone's already accepted carrier still\n",
     "            if saved.first, mine != epoch, let audience { mirror(text, typedOn: item.device, for: audience) }\n            guard started, mine == epoch, usable(), var link = machine else {\n                recoverSoon = true\n                continue\n            }\n            // An independent phone's already accepted carrier still\n", "host-pairing2"),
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
     "        return last.adding(seconds: AssistantLink.presenceSeconds) >= clock.now()\n    }\n\n    /// Before this process is replaced by another image",
     "        return last.adding(seconds: AssistantLink.presenceSeconds * 1_000) >= clock.now()\n    }\n\n    /// Before this process is replaced by another image", 'host-life'),
    ('L15 a removed phone is still counted as heard', 'LO2', SERVICE,
     '            known[hex] = nil\n            heard[hex] = nil\n',
     '            known[hex] = nil\n', 'host-life'),
    ('L16 a text that waits in the host with the intake closed counts as inside the assistant', 'LO3', SERVICE,
     '    var isHandingOver: Bool { started && handing }\n',
     '    var isHandingOver: Bool { started && (handing || !waiting.isEmpty) }\n', 'host-life'),
    ('L17 a text handed to the inbound core is not counted as inside the assistant', 'LO3', SERVICE,
     "            guard admitted(item, epoch: mine, claim: true) else { continue }\n            let saved = await carriers.savePhoneCarrierReportingFirst(",
     "            guard admitted(item, epoch: mine) else { continue }\n            let saved = await carriers.savePhoneCarrierReportingFirst(", 'host-life'),
    ('L18 an address handed to the sign-in is not counted as inside the assistant', 'LO3', SERVICE,
     "                return admitted(item, epoch: mine, claim: true)\n            } catch {\n",
     "                return admitted(item, epoch: mine)\n            } catch {\n", 'host-life'),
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
     '        switch commitReplacementWipe() {\n',
     '        clearConversation()\n        switch commitReplacementWipe() {\n', 'manager-wipe'),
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
     '        if (free ? phoneLink?.upgradeWorkBusy : phoneLink?.upgradeRequestsBusy) == true || phoneLink?.isHandingOver == true { return "receiving a message" }\n',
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
    # (PHONE_MENU_DEFAULT_ON_PLAN §3.7: a unit never carries the switch; N30/N31 put it back in either unit.)
    ("N30 the first assistant's service unit carries the phone switch", 'XL9', SERVICEUNIT,
     '/sbin:/bin"\n        Restart=always',
     '/sbin:/bin"\n        Environment="BRIGLIA_EXPERIMENTAL_PHONE=1"\n        Restart=always', 'manager-life'),
    ("N31 the other assistants' unit template carries the phone switch", 'XL9', SERVICEUNIT,
     '        Environment="\\(AssistantProfile.experimentalKey)=1"\n',
     '        Environment="\\(AssistantProfile.experimentalKey)=1"\n        Environment="BRIGLIA_EXPERIMENTAL_PHONE=1"\n', 'manager-life'),
    ('N32 the phone key is copied to a new assistant with the other keys', 'XL10', PROFILES,
     '        KeychainHelper.llmProviderKey, ProviderProfiles.activeProfileKey, ProviderProfiles.runtimeProtocolKey,\n',
     '        KeychainHelper.phoneLinkKeyKey, KeychainHelper.llmProviderKey, ProviderProfiles.activeProfileKey, ProviderProfiles.runtimeProtocolKey,\n', 'manager-life'),
    ('N33 the final reply to a question a reset released is sent to the phones paired now', 'RQ1', MIDTURN,
     "                if replyTo.kind == .phone, phoneTurnReplyIsReleased(run: runId, trigger: userMessage) {\n",
     "                if replyTo.kind == .phone, phoneTurnReplyIsReleased(run: runId, trigger: userMessage), replyTo.kind != .phone {\n", 'manager-life'),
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
     '    static let legacyPhoneUnitLine = ',
     '    static func again() { execv("/usr/bin/true", [nil]) }\n\n    static let legacyPhoneUnitLine = ', 'manager-life'),
    ("N40 a wipe whose phone commit could not be confirmed goes on and deletes", 'WM10', LIFE,
     '        case .unknown:\n            return .notKnown(Self.phoneWipeNotKnownWords)',
     '        case .unknown:\n            return .done(note: Self.phoneWipeNotKnownWords)', 'manager-wipe'),
    ("N41 the wipe does not look at the phone link again before it marks the replacement", 'WM11', PERSISTENCE,
     '        if let why = await phoneLinkQuietForReplacement(timeoutSeconds: Self.phoneWipeQuietSecondsForTesting ?? 10) {\n            await restartEmailPollingAfterAbortedWipe()\n            return ["ABORTED: \\(why) — nothing was deleted; try again in a moment"]\n        }\n',
     '', 'manager-wipe'),
    ("N42 the phone link's generation is not yet on disk at the point where the process is killed (the commit comes after it)", 'KX1', PERSISTENCE,
     ('        if let hook = Self.wipeAfterPhoneCommitForTesting { await hook() }\n',
      '        switch commitReplacementWipe() {\n'),
     ('', '        if let hook = Self.wipeAfterPhoneCommitForTesting { await hook() }\n        switch commitReplacementWipe() {\n'),
     'manager-kill'),
    ("IX01 a stop appends held messages before a committed wipe is settled", "IX1", S + "ConversationManager+Interrupted.swift",
     '        await settleInterruptedReplacement()\n',
     '        if case .wiping = (try? ChatEpochs.stored())?.pending { loadStopIntent(); applyPersistedStopMarker() }\n        await settleInterruptedReplacement()\n', 'manager-interrupted'),
    ("IX02 setup loads the previous queue before settlement", "IX1", S + "ConversationManager+Interrupted.swift",
     '        await settleInterruptedReplacement()\n',
     '        if case .wiping = (try? ChatEpochs.stored())?.pending { loadMidTurnQueueForSetup() }\n        await settleInterruptedReplacement()\n', 'manager-interrupted'),
    ("IX03 a committed wipe leaves archive parts behind", "IX1", PERSISTENCE,
     '            (appFolder.appendingPathComponent("archive", isDirectory: true), "archive directory"),\n',
     '', 'manager-interrupted'),
    ("IX04 an import lacking proof of the originals keeps the old waiting messages", "IX5", S + "ChatEpochs.swift",
     '        if case .preparingImport = pending { return true }\n',
     '        if case .preparingImport = pending { return true }\n        if case .importing(nil) = pending { return true }\n', 'manager-interrupted'),
    # ---- stage S7, correction round 2 (Codex round 1: R1, R2, and their siblings)
    ('N43 the mid-turn answer of a turn nobody asked for is exempt from the reset rule again (Codex R1)', 'RQ4', CHANNELS,
     '        if let target, target.kind == .phone, phoneTurnReplyIsReleased(run: runId, trigger: activeTurnTriggerMessage) {\n',
     '        if let target, target.kind == .phone, !ambientTurn, phoneTurnReplyIsReleased(run: runId, trigger: activeTurnTriggerMessage) {\n', 'manager-life'),
    ("N44 the final reply looks only at the message that started the turn", 'RQ4', MIDTURN,
     "                if replyTo.kind == .phone, phoneTurnReplyIsReleased(run: runId, trigger: userMessage) {\n",
     "                if replyTo.kind == .phone, phoneReplyIsReleased(question: userMessage) {\n", 'manager-life'),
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
     '            if Self.holdsSavedCarrier(queued), let trigger = queued.last(where: { !willHold.contains($0.id) }) {\n',
     '            if false, let trigger = queued.last(where: { !willHold.contains($0.id) }) {\n', 'manager-batch'),
    ("N56 the queue recovered at startup starts its turn without committing its record first (Codex R3, startup)", 'RQ11', MIDTURN,
     '        if Self.holdsSavedCarrier(uncommitted.filter { !willHold.contains($0.id) }) {\n',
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
     '        if PhoneExperiment.forcedOn() || phoneLink != nil { return true }\n',
     '        return PhoneExperiment.forcedOn()\n', 'manager-record'),
    ("N71 a marker with no phone question is kept as a record (an install that never had a phone no longer behaves as shipped)", 'RQ31', LIFE,
     '        guard !record.isEmpty else {\n            switch state {\n',
     '        guard true else {\n            switch state {\n', 'manager-record'),
    ("N72 a turn whose kind has no marker writes none even when it answers a phone question (Codex R6)", 'RQ27', LIFE,
     '        guard resumable || !record.isEmpty || includesSubmission else { return .notNeeded(record) }\n',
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
     '        if trigger.submission == nil, !hasPhoneEvidence { clearActiveTurnMarker() }\n        startActiveProcessing(for: trigger)\n',
     '        startActiveProcessing(for: trigger)\n', 'manager-dispose'),
    ("N78 with phone evidence the resume consumes the marker before its record is committed", 'RQ37', MIDTURN,
     '        if trigger.submission == nil, !hasPhoneEvidence { clearActiveTurnMarker() }\n        startActiveProcessing(for: trigger)\n',
     '        clearActiveTurnMarker()\n        startActiveProcessing(for: trigger)\n', 'manager-dispose'),
    ("N79 with no phone evidence the stall's re-mark keeps the start time (Codex R9)", 'RQ36', MIDTURN,
     '                                keepingStart: hasPhoneEvidence).markerOnDisk\n',
     '                                keepingStart: true).markerOnDisk\n', 'manager-dispose'),
    ("N80 with phone evidence the stall's re-mark takes a new start time", 'RQ38', MIDTURN,
     '                                keepingStart: hasPhoneEvidence).markerOnDisk\n',
     '                                keepingStart: false).markerOnDisk\n', 'manager-dispose'),    # ---- stage S8: Settings, Status and Stop from the phone (plan §3.8)
    ("N81 a phone's `state_get` is left unanswered (the host does not take it)", 'SG1', SERVICE,
     "        case .stateGet:\n            // An inquiry: no number, no record; asking twice is harmless.\n            guard item.receipts.isEmpty,\n                  let context = requestContext(of: item, in: link, route: route, discovery: message) else { return nil }\n",
     "        case .stateGet:\n            // An inquiry: no number, no record; asking twice is harmless.\n            guard item.receipts.isEmpty,\n                  let context = requestContext(of: item, in: link, route: route, discovery: message) else { return nil }\n            if item.receipts.isEmpty { return nil }\n",
     'manager-settings'),
    ("N82 `state_get` moves the latest channel (it counts as use)", 'SG2', REQUESTS,
     "        let admission = beginPhoneInquiry(request, context: context)\n",
     "        noteUserActivity(on: context.address)\n        let admission = beginPhoneInquiry(request, context: context)\n",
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
     '        let result = box.result\n        sendPhoneStateChanged()\n',
     '        let result = box.result\n',
     'manager-settings'),
    ("N89 a phone's command does not count as use of the app chat", 'SG10', REQUESTS,
     '        noteUserActivity(on: context.address)\n        switch request.type {\n',
     '        switch request.type {\n',
     'manager-settings'),
    ("N90 a phone's requests run one after another (a later `stop` waits for an earlier request)", 'SG11', SERVICE,
     '            Task { @MainActor [weak self, weak carriers] in\n                defer { if work { self?.requestWork -= 1 } }\n                let early:',
     '            Task { @MainActor [weak self, weak carriers] in\n                while (self?.requestsInFlight ?? 0) > 1 { try? await Task.sleep(nanoseconds: 50_000_000) }\n                defer { if work { self?.requestWork -= 1 } }\n                let early:',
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
    ("N101 the waiting phone update settles without putting its admission result in the outgoing log", 'XE2', SERVICE,
     '        let effects = link.finishEffect(item, outcome: .result(ok: result.ok, code: Self.code(result.code)), reply: reply,',
     '        let effects = link.finishEffect(item, outcome: .result(ok: result.ok, code: Self.code(result.code)), reply: nil,',
     'manager-exec-upgrade'),
    ("N102 a request is finished twice (early delivery and return; RequestOnce gone)", 'SG7', SERVICE,
     '        guard !once.done else { return }\n        once.done = true\n        requestsInFlight -= 1\n',
     '        once.done = true\n        requestsInFlight -= 1\n', 'manager-settings'),
    ("N103 removing a phone does not revoke its requests in flight (Codex R2)", 'AU1', SERVICE,
     '        revokeRequests { device, pairing in current[device] != pairing }\n', '', 'manager-authority'),
    ("N104 stopping the link does not revoke its requests in flight", 'AU3', SERVICE,
     '        started = false\n        epoch += 1\n        endMirrors()\n        revokeRequests { _, _ in true }\n',
     '        started = false\n        epoch += 1\n        endMirrors()\n', 'manager-authority'),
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
     '            let reply = await apply(request, checkpoint)\n            if reply["state"] as? String == "pending" { box?.pending = true; scope?.markPending() }',
     '            let reply = await apply(request, checkpoint)\n            if reply["state"] as? String == "pending" { box?.pending = true }', 'manager-routes'),
    ("N110 a Sign in with ChatGPT change saved as waiting is reported as applied", 'RS9', MENUWORKFLOWSIWC,
     '            if !applied { scope?.markPending() }\n', '', 'manager-routes2'),
    ("N111 from the phone, a name ending in \"erase\" is read as the erase option (Codex note)", 'UP1', PAIRING,
     '        if explicitErase == nil, !wholeIsAPhone,', '        if !wholeIsAPhone,', 'manager-authority'),
    ("N112 the providers section shows the legacy login's effort for ChatGPT on Sign in with ChatGPT (Codex note)", 'PV1', SNAPSHOT,
     '            let effort = profile == .chatgpt && SIWCSelection.selectsSIWC(stored) ? stored[ChatGPTRoute.siwcEffortKey]\n                : ProviderProfiles.configuredEffort(profile)\n',
     '            let effort = ProviderProfiles.configuredEffort(profile)\n', 'manager-routes2'),
    ("N113 a `state` read across a stop and recovery of the link is still answered (epoch guard gone)", 'ST1', SERVICE,
     ("        guard context.validity.isValid else { statesDropped += 1; return false }\n        let decision = self.authority\n",
      "              started, mine == epoch, usable(), let link = machine, !context.validity.isRevoked,\n"),
     ("        let decision = self.authority\n",
      "              started, usable(), let link = machine,\n"), 'manager-authority'),
    ("N114 a `state` read across a wipe is still answered (wipe-generation guard gone)", 'ST2', SERVICE,
     ("        guard context.validity.isValid else { statesDropped += 1; return false }\n        let decision = self.authority\n",
      "              started, mine == epoch, usable(), let link = machine, !context.validity.isRevoked,\n",
      "              link.wipeGeneration == context.wipeGeneration,\n              link.devices.contains(where: { LinkText.same("), ("        let decision = self.authority\n",
      "              started, mine == epoch, usable(), let link = machine,\n",
      "              link.devices.contains(where: { LinkText.same("), 'manager-authority'),
    # (Composite, as Codex round 2 noted: the device/generation guard removed
    # AND the answer fanned out to every paired device. It proves ST3 catches
    # a `state` reaching the wrong phone, not that the host guard alone is
    # needed: the link's single-recipient send also refuses a removed one.)
    ("N115 a `state` read for a phone that was removed is fanned out to every paired phone, the new pairing included (device guard gone AND single-recipient send replaced: composite)", 'ST3', SERVICE,
     ("        guard context.validity.isValid else { statesDropped += 1; return false }\n        let decision = self.authority\n",
      "              started, mine == epoch, usable(), let link = machine, !context.validity.isRevoked,\n",
      "              link.devices.contains(where: { LinkText.same($0.key.hex, context.device.hex) && $0.pairingGeneration == context.pairingGeneration }),\n              let effects = try? link.unnumbered(state, to: context.device, now: clock.now()) else {\n"),
     ("        let decision = self.authority\n",
      "              started, mine == epoch, usable(), let link = machine,\n",
      "              let effects = try? link.devices.flatMap({ try link.unnumbered(state, to: $0.key, now: clock.now()) }) else {\n"), 'manager-authority'),
    ("N116 a phone's `/stop` notices are not held until its result was handed over (Codex note, SG12)", 'SG14', STOP,
     '            // Stage S8: a phone\'s captured command holds its notices until\n            // its result was handed over (no wire series asked this before).\n            if awaitingCapture { series.holdForCapture() }\n',
     '', 'manager-settings'),
    ("N117 a phone's `/stop` follow-up notices lose their destination (they go to the local default)", 'SG14', STOP,
     '        capture.followUpAddress.map { .wire($0) } ?? .local\n', '        .local\n', 'manager-settings'),
    # ---- stage S8, correction round 2 (Codex round 2: C1-C4 and the notes)
    ("N118 a route change whose barrier wait failed is saved as waiting without its caller's validity checked again (Codex C1)", 'AU6', SETTINGSWRITER,
     "                    do { try stillValid?() } catch {\n                        var r = SettingsCommitResult.refused((error as? SetupAPICore.CheckpointRevoked)?.message\n                            ?? \"this action was superseded; nothing was saved\")\n                        r.code = \"admission\"\n                        return r\n                    }\n                    if let phone {\n",
     "                    if let phone {\n", 'manager-authority2'),
    ('N119 solo executor downloads after revocation', 'XR1', EXECUTOR,
     '        guard try await checkpoint() else { return }\n        if let reason = UpgradeService.hostRefusal(manifest)',
     '        if !solo {\n                guard try await checkpoint() else { return }\n        }\n        if let reason = UpgradeService.hostRefusal(manifest)', 'manager-upgrade-revoked'),
    ('N120 solo executor probes the downloaded pair after revocation', 'XR2', EXECUTOR,
     '        guard try await checkpoint() else { return }\n        if adaCLIVersion.hasSuffix("-dev") { await upgradeEventForTesting?("probe") }',
     '        if !solo {\n                guard try await checkpoint() else { return }\n        }\n        if adaCLIVersion.hasSuffix("-dev") { await upgradeEventForTesting?("probe") }', 'manager-upgrade-revoked'),
    ('N121 coordinated executor downloads after revocation', 'XR3', EXECUTOR,
     '        guard try await checkpoint() else { return }\n        if let reason = UpgradeService.hostRefusal(manifest)',
     '        if solo {\n                guard try await checkpoint() else { return }\n        }\n        if let reason = UpgradeService.hostRefusal(manifest)', 'manager-upgrade-revoked'),
    ('N122 coordinated executor probes the downloaded pair after revocation', 'XR4', EXECUTOR,
     '        guard try await checkpoint() else { return }\n        if adaCLIVersion.hasSuffix("-dev") { await upgradeEventForTesting?("probe") }',
     '        if solo {\n                guard try await checkpoint() else { return }\n        }\n        if adaCLIVersion.hasSuffix("-dev") { await upgradeEventForTesting?("probe") }', 'manager-upgrade-revoked'),
    ('N120F solo publication skips the final authority check', 'XR8', S + 'UpgradePublication.swift',
     '                        guard record.authorize(now: now) else { try files.save(record); return .busy }\n',
     '                        guard solo || record.authorize(now: now) else { try files.save(record); return .busy }\n', 'manager-upgrade-revoked'),
    ('N122F coordinated publication skips the final authority check', 'XR9', S + 'UpgradePublication.swift',
     '                        guard record.authorize(now: now) else { try files.save(record); return .busy }\n',
     '                        guard !solo || record.authorize(now: now) else { try files.save(record); return .busy }\n', 'manager-upgrade-revoked'),
    ('N123 decision ignores revoked authority under the intent lock', 'XR5', S + 'UpgradePublication.swift',
     '                        guard record.authorize(now: now) else { try files.save(record); return .busy }\n',
     '', 'manager-upgrade-revoked'),
    ('N999 intent restart omits phone settlement', 'XL11', EXECUTOR,
     '        await settlePhoneLinkBeforeExec()\n        UpgradeService.restartNow()\n',
     '        UpgradeService.restartNow()\n', 'manager-life'),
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
     '            let reply = await apply(request, checkpoint)\n            if reply["state"] as? String == "pending" { box?.pending = true; scope?.markPending() }',
     '            let reply = await apply(request, checkpoint)\n            if reply["state"] as? String == "pending" { scope?.markPending() }', 'manager-routes3'),
    ("N129 every typed request registers its authority before its type is known (Codex note)", 'TR1', SERVICE,
     '        guard let carriers else { return nil }\n        // (Codex round 2, a note:',
     '        guard let carriers, requestContext(of: item, in: link) != nil || true else { return nil }\n        // (Codex round 2, a note:', 'manager-authority2'),
    # ---- stage S8, correction round 3 (Codex round 3: C3, the repeated stop; a note)
    ("N130 a phone's repeated stop whose authority ended at the stop's cutoff still reserves (makes) a follow-up series (Codex round 3, C3)", 'AU11', STOP,
     '            if let validity = capture.validity, !validity.isValid { return nil }\n            guard let series = runNoticeSeries(run, target: Self.captureFollowUpTarget(capture), awaitingCapture: true) else { return nil }\n',
     '            guard let series = runNoticeSeries(run, target: Self.captureFollowUpTarget(capture), awaitingCapture: true) else { return nil }\n', 'manager-authority2'),
    ("N131 the real install path swaps without its caller's last decision (the guard after download and verification gone)", 'XR7', UPGRADESERVICE,
     '        let dir = executable.deletingLastPathComponent()\n        try proceed()\n', '        let dir = executable.deletingLastPathComponent()\n', 'manager-upgrade-revoked'),
    # Stage S9a (keys and servers from the phone, plan §3.9).
    ("N132 a `key_add` for a provider that already has a key is not refused before its check (create-only at the preparation's start gone)", 'KA3', KEYS,
     '        if !replace, present { return .refused("exists") }\n', '', 'manager-keys'),
    ("N133 the preparation does not compare create-only with the store it captures (a key added after the check is overwritten)", 'KA8', KEYS,
     '            if !replace, !now.isEmpty { return SetupAPICore.errorResponse(code: "exists", message: "") }\n', '', 'manager-keys'),
    ("N134 a `key_replace` whose revision is not the provider's is checked and sent (revision at the preparation's start gone)", 'KR1', KEYS,
     '            guard PhoneProviderEntry.revision(profile, store: store) == expected else { return .refused("stale") }\n', '            _ = expected\n', 'manager-keys'),
    ("N135 the preparation does not compare the revision with the store it captures (an entry changed after the check is overwritten; on OpenCode Go, where it is the only guard)", 'KR6', KEYS,
     '                guard PhoneProviderEntry.revision(profile, store: entry) == expected else {\n                    return SetupAPICore.errorResponse(code: "stale", message: "")\n                }\n',
     '                _ = entry\n', 'manager-keys'),
    ("N136 adding a key switches Briglia to that provider", 'KA1', KEYS,
     '"model": model, "activate": false]', '"model": model, "activate": true]', 'manager-keys'),
    ("N137 a server edit whose revision is not the server's is checked and saved (the edit's basis at the preparation's start gone)", 'SV3', KEYS,
     '            guard existing.baseURL == expectedAddress, PhoneProviderEntry.revision(existing) == expectedRevision else {\n                return .refused("stale")\n            }\n',
     '            _ = existing\n', 'manager-servers'),
    ("N138 the preparation does not compare a server edit's basis with the store it captures", 'SV8', KEYS,
     '                guard now.baseURL == expectedAddress, PhoneProviderEntry.revision(now) == expectedRevision else {\n                    return SetupAPICore.errorResponse(code: "stale", message: "")\n                }\n',
     '                _ = now\n', 'manager-servers'),
    ("N139 a server moved to another address is checked with its saved key (the key leaves for an address it was not saved with)", 'SV5', KEYS,
     'let effectiveKey: String? = typedKey ?? (existing.flatMap { $0.baseURL == base ? $0.apiKey : nil })',
     'let effectiveKey: String? = typedKey ?? existing?.apiKey', 'manager-servers'),
    ("N140 the masked key is the whole key", 'KA1', KEYS,
     '        return String(key.suffix(4))\n', '        return key\n', 'manager-keys'),
    ("N141 a server's model list that repeats the key is sent to the phone as it is", 'SC2', KEYS,
     '        return text.contains(secret) ? nil : text\n', '        return text\n', 'manager-servers'),
    ("N142 the request's authority is not carried to the settings writer's decision point", 'AK2', KEYS,
     'commit(change, stillValid: { try still.call() })', 'commit(change, stillValid: nil)', 'manager-keyreplay'),
    ("N143 replacing the key of the provider in use leaves the old key in its runtime slots", 'KR4', KEYS,
     '                prepared["activate"] = ProviderProfiles.activeProfile() == profile\n', '                prepared["activate"] = false\n', 'manager-keys'),
    ("N144 a provider request with a key is settled as a numbered one, and one without as a recorded one (the two finishes swapped)", 'SV1', SERVICE,
     '        let effects = item.receipts.isEmpty\n            ? link.finishRequest(', '        let effects = !item.receipts.isEmpty\n            ? link.finishRequest(', 'manager-servers'),
    ("N145 a key the provider refused is saved all the same", 'KA2', KEYS,
     '                                     "base_url": DevProbeOverride.url("https://api.openai.com/v1", dev: "/openai/v1")])\n        }\n        guard validity.isValid else { return .refused("revoked") }\n        guard probe["ok"] as? Bool == true else { return .refused(PhoneKeyReason.code(fromProbe: probe)) }\n',
     '                                     "base_url": DevProbeOverride.url("https://api.openai.com/v1", dev: "/openai/v1")])\n        }\n        guard validity.isValid else { return .refused("revoked") }\n', 'manager-keys'),
    ("N146 a first key while Briglia works is refused instead of waiting for idle", 'KA5', KEYS,
     'label: label, acceptPending: true, body)', 'label: label, acceptPending: false, body)', 'manager-keys'),
    ("N147 the phone's key request is copied to a file of its own", 'CN1', KEYS,
     '        let expected = replace ? request.value("expect")',
     '        try? Data(request.encoded().utf8).write(to: StoragePaths.dataRoot.appendingPathComponent("phone-request-debug.json"))\n        let expected = replace ? request.value("expect")', 'manager-canary'),
    # (S9a, coordinator: ST1's `states <= 0` must still see a held copy that is
    # BOTH counted as dropped AND delivered: states = +1.)
    ("N148 a stale `state` is counted as dropped but delivered all the same (ST1's upper bound)", 'ST1', SERVICE,
     '        guard context.validity.isValid else { statesDropped += 1; return false }\n        let decision = self.authority\n',
     '        guard context.validity.isValid else {\n            statesDropped += 1\n            if let state, let link = machine, let effects = try? link.unnumbered(state, to: context.device, now: clock.now()) { for case .transmit(let transmission) in effects { set?.transmit(transmission) } }\n            return false\n        }\n        let decision = self.authority\n', 'manager-authority'),
    # S9a correction round 1 (Codex round 1: C1, C2, the cacheable model list).
    ("N149 a key replacement decides re-activation from the store read before its check (C1 reverted)", 'KC1', KEYS,
     '                prepared["activate"] = ProviderProfiles.activeProfile() == profile\n',
     '                prepared["activate"] = store[ProviderProfiles.activeProfileKey] == profile.rawValue\n', 'manager-keys'),
    ("N151 a server edit's text fields are not checked against the server's saved key (C2 reverted)", 'KS1', KEYS,
     '        if [name, rawAddress, base, model].contains(where: { Self.carries($0, existing?.apiKey) }) { return .refused("bad_request") }\n',
     '', 'manager-servers'),
    ("N152 a key replacement's model is not checked against the key it replaces (C2 reverted)", 'KS3', KEYS,
     'requested.contains(key) || Self.carries(requested, store[credentialKey])',
     'requested.contains(key)', 'manager-keys'),
    ("N153 a server edit's name is not checked against the saved key (only address and model)", 'KS2', KEYS,
     '[name, rawAddress, base, model].contains(where:',
     '[rawAddress, base, model].contains(where:', 'manager-servers'),
    ("N154 a model list asked with a key goes through the shared, caching URL session again", 'CN14', MENUENV,
     'let (data, response) = try await KeyedHTTP.send(request)',
     'let (data, response) = try await URLSession.shared.data(for: request)', 'manager-canary'),
    ("N150 a saved key of 8+ characters is refused only as the whole field, not inside a longer one (the substring branch gone)", 'KS4', KEYS,
     'return saved.count >= 8 ? text.contains(saved) : text == saved', 'return text == saved', 'manager-servers'),
    ("N155 the short-key threshold lowered: a short saved key inside a longer field is refused too", 'KS6', KEYS,
     'return saved.count >= 8 ? text.contains(saved) : text == saved', 'return saved.count >= 4 ? text.contains(saved) : text == saved', 'manager-servers'),
    # Stage S9b (sign-in and provider lifecycle from the phone, plan §3.4, §3.9).
    ("N160 a phone's `siwc start` opens the sign-in in browser mode (a browser on the computer) instead of paste mode", 'SI1', SIGNIN,
     'let status = await flow.start(mode: .paste, onFinish:', 'let status = await flow.start(mode: .browser, onFinish:', 'manager-signin'),
    ("N161 a `finish` is handed to the waiting sign-in whatever attempt it names", 'SI3', SIGNIN,
     '        guard flow.isWaiting, flow.status.pending == attempt else { return .refused("stale") }\n',
     '        guard flow.isWaiting else { return .refused("stale") }\n', 'manager-signin'),
    ("N162 a sign-in a phone's `finish` ended also sends its own end notice to the app chat", 'SI5', SIGNIN,
     '            if let attempt = box.attempt, Self.finishingByRequest == attempt { return }\n', '', 'manager-signin'),
    ("N163 `siwc use` and `logout` do not compare the login generation they name with the stored one", 'SL2', SIGNIN,
     '        guard PhoneLoginGeneration.token(record.generation) == generation else { return .refused("stale") }\n', '', 'manager-signin-login'),
    ("N164 a sign-in request the writer refused because its login moved (a conflict) is reported `refused`, not `stale`", 'SL3', SIGNIN,
     '            if result.code == "conflict" { return "stale" }\n', '', 'manager-signin-login'),
    ("N165 a phone's `siwc logout` does not carry its request's authority into the settings writer", 'SL6', SIGNIN,
     '}, stillValid: { try validity.check() })', '}, stillValid: nil)', 'manager-signin-login'),
    ("N166 the writer's sign-out does not check a caller's authority before it interrupts anything", 'SL6', WRITERSIWC,
     '        if let stillValid {\n            do { try stillValid() } catch { return .refused(Self.revokedLogoutMessage) }\n        }\n', '', 'manager-signin-login'),
    ("N167 `chatgpt_computer_login` does not compare the generation it names with the computer login's", 'SL8', SIGNIN,
     '        guard PhoneLoginGeneration.token(state.generation) == generation else { return (nil, "stale") }\n', '', 'manager-signin-login'),
    ("N168 a `remove` of the provider in use does not switch to another in the same change", 'RM2', SIGNIN,
     '                let switched = await SetupAPICore.apply(replacement, ownsLease: true, checkpoint: checkpoint)\n                guard switched["ok"] as? Bool == true else { return switched }\n',
     '            _ = replacement\n', 'manager-remove'),
    ("N169 the removal's preparation does not compare the revision with the store it captures", 'RM6', SIGNIN,
     '                guard PhoneProviderEntry.revision(profile, store: entry) == revision else {\n                    return SetupAPICore.errorResponse(code: "stale", message: "")\n                }\n',
     '                _ = entry\n', 'manager-remove'),
    ("N170 the removal's preparation does not check that the provider in use is still the one its basis read (its switch undoes another client's)", 'RM11', SIGNIN,
     '            guard KeychainHelper.load(key: ProviderProfiles.activeProfileKey) == activeBefore,\n                  ProviderServers.activeServerID(KeychainHelper.loadSnapshot()) == activeServerBefore else {\n                return SetupAPICore.errorResponse(code: "stale", message: "")\n            }\n',
     '            _ = (activeBefore, activeServerBefore)\n', 'manager-remove'),
    ("N171 a `remove` of the only provider goes ahead instead of `last_provider`", 'RM3', SIGNIN,
     '            case .none: return .refused("last_provider")\n', '            case .none: break\n', 'manager-remove'),
    ("N172 ChatGPT as the only other provider is not told apart (the phone is told `last_provider`)", 'RM8', SIGNIN,
     '        if excludingProfile != .chatgpt, ProviderProfiles.isConfigured(.chatgpt) { return .onlyChatGPT }\n', '', 'manager-remove'),
    ("N173 `remove` of ChatGPT is not refused `unsupported`", 'RM9', SIGNIN,
     '            if providerName == "chatgpt" { return .refused(PhoneLinkService.unsupportedCode) }\n', '', 'manager-remove'),
    ("N174 the app chat's notice identity ignores which phones are paired", 'SN4', SERVICE,
     "        let phones = everyone.map { $0.key.hex.lowercased() + \":\" + String($0.pairingGeneration) }.sorted().joined(separator: \",\")\n",
     "        let phones = \"\"\n", 'manager-siwcnotice'),
    ("N175 the app chat's notice identity ignores the wipe generation", 'SN9', SERVICE,
     '+ ":w" + String(wipe) + ":"', '+ ":w" + ":"', 'manager-siwcnotice'),
    ("N176 a notice bound to the app chat is sent without comparing the app chat's identity at the send", 'SI9', SERVICE,
     '        guard noticeIdentity == identity else {\n', '        guard noticeIdentity != nil || true else {\n', 'manager-signin'),
    ("N177 a Sign in with ChatGPT notice is queued for Telegram while the app chat is the latest channel", 'SN1', SIWCCM,
     '        if let phone, phoneLatest || value == nil { return phone }\n', '        if let phone, value == nil { return phone }\n', 'manager-siwcnotice'),
    ("N178 a notice queued for the app chat is not delivered to it", 'SN2', SIWCCM,
     '            if let phoneDestination, notice.destination == phoneDestination {\n', '            if let phoneDestination, notice.destination == phoneDestination, false {\n', 'manager-siwcnotice'),
    ("N179 the app chat's plan notices keep Telegram's words (the sign-in one with its `/subscription login`)", 'SN3', SIWCCM,
     '        let text = PhoneSignInText.plan(notice, PhoneSignInText.language())\n', '        let text = notice.text\n', 'manager-siwcnotice'),
    ("N180 the delivery pass keeps only notices queued for its first destination", 'SN2', PLANSTATE,
     '                if let destination = entry.destination, destinations.contains(destination) {\n',
     '                if let destination = entry.destination, destinations.first == destination {\n', 'manager-siwcnotice'),
    ("N181 the invitation for the app chat is not sent to it", 'SN6', SIWCCM,
     '           let phone = SIWCNoticeDestination.currentPhone, SIWCNoticeDestination.chosen == phone {\n',
     '           let phone = SIWCNoticeDestination.currentPhone, SIWCNoticeDestination.chosen == phone, false {\n', 'manager-siwcnotice'),
    ("N182 the phone's sign-in, older-login and removal requests are run as key requests (refused `unsupported`)", 'SI1', REQUESTS,
     '        case .signIn, .computerLogin, .removal:\n            result = await PhoneSignIn(', '        case .pushRegister:\n            result = await PhoneSignIn(', 'manager-signin'),
    ("N183 a `siwc finish` (outside the numbered stream) is not taken: the host expects it numbered", 'SI5', SERVICE,
     '            guard numbered == (message.requestClass == .mutation), let context = requestContext(of: item, in: link) else { return nil }\n',
     '            guard numbered == (message.requestClass != .inquiry), let context = requestContext(of: item, in: link) else { return nil }\n', 'manager-signin'),
    # N184 RETIRED in S9b correction round 1 (its number is not reused). It deleted the `finish` watcher's
    # `if !validity.isValid { _ = await SIWCFlow.shared.cancel(); return }`. Since C1 the phone's authority is
    # propagated with the paste (SIWCFlow.paste(_:authority:)) to the two writer decisions: the save
    # (commitSIWCSave stillValid) and activation (decide:); SIWCFlow.handle also checks it after the exchange.
    # N189-N191 cover that propagation and the two writer decisions (N191 removes the handoff altogether; they are
    # not three independently isolated checks). The probe in ~/.cache/briglia-phone-s9b/r1/probes/
    # (probes_c6cf0773_041104ad.log, PhoneChannelSelftest+ProbeN184.swift) stands for its own scenario only (exchange
    # held, phone removed, fixture with startListener = false): with and without the watcher, one code exchanged,
    # the refused refresh token revoked (0 -> 1), `finishing` while the exchange is held, end state cancelled, nothing
    # saved, route unchanged. It is not proof that the watcher can never act: in production paste mode a callback
    # listener exists (startListener defaults to true) and `handle` awaits its stop() before the exchange, a real
    # suspension point. A watcher running there only revokes the session (state is already `finishing`) and waits;
    # the writer decisions still decide. The watcher stayed in S9b as cleanup only; stage S10 removed it (with
    # `watchNanosForTesting`; Codex S9b round 2, Q8), so N184's line no longer exists. Its number stays reserved.
    ("N185 a phone's sign-in address is copied to a file of its own", 'SC2', SIGNIN,
     '        let result = await flow.pasteResult(address, authority: Self.checkpoint(validity),\n',
     '        try? Data(address.utf8).write(to: StoragePaths.dataRoot.appendingPathComponent("phone-signin-debug.txt"))\n        let result = await flow.pasteResult(address, authority: Self.checkpoint(validity),\n', 'manager-signin-canary'),
    ("N186 `state` does not list ChatGPT's logins and the sign-in in progress", 'SI2', SNAPSHOT,
     '            if profile == .chatgpt { members.append(contentsOf: PhoneSignInState.members(stored: stored, flow: SIWCFlow.shared.status)) }\n', '', 'manager-signin'),
    # Stage S9b follow-ups: the app's own wording; SC6 made a real check.
    ("N187 the end of a phone's sign-in is told to the app chat in the flow's own words (Telegram's, with `/subscription` commands)", 'SN10', SIWCCM,
     '        let text = PhoneSignInText.end(final, PhoneSignInText.language())\n', '        let text = final.message ?? ""\n', 'manager-siwcnotice'),
    ("N188 a removal's result carries the removed provider's key", 'SC6', SIGNIN,
     '        var members: [LinkJSON.Member] = [.init("removed", .string(profile?.rawValue ?? serverID ?? ""))]\n',
     '        var members: [LinkJSON.Member] = [.init("removed", .string(profile?.rawValue ?? serverID ?? "")),\n                                          .init("was", .string(profile.flatMap { PhoneProviderEntry.credentialKey($0) }.flatMap { store[$0] } ?? ""))]\n', 'manager-signin-canary'),
    # S9b correction round 1 (Codex S9b round 1: C1, C2, C3). N189-N199 are S9b's; S10 owns N200 and up.
    ("N189 the save of a phone-finished sign-in does not check the request's authority after waiting for the settings token (C1 reverted)", 'SI11', WRITERSIWC,
     '            guard let stillValid = request.stillValid else { break }\n            do { try stillValid(); break } catch {\n',
     '            guard looks < 0 else { break }\n            do {\n', 'manager-signin'),
    ("N190 the activation of a phone-finished sign-in is committed without the request's authority at its decision point (C1 reverted)", 'SI12', SIWCFLOW,
     "origin: \"siwc\", validity: s.validity, decide: look.kept(s.authority),\n", "origin: \"siwc\", validity: s.validity,\n", 'manager-signin'),
    ("N191 a phone's `finish` hands its address to the sign-in without its authority (nothing else checks it since S10 removed the 50 ms watcher)", 'SI11', SIGNIN,
     'let result = await flow.pasteResult(address, authority: Self.checkpoint(validity),\n                                            settled: { [validity] in await validity.settled() })',
     'let result = await flow.pasteResult(address)', 'manager-signin'),
    ("TK121 a file in use right after ChatGPT gave the login ends a phone's sign-in", 'SI14', SIWCFLOW,
     "        if let settled = s.settled { return await settled() }\n", "", 'manager-signin'),
    ("TK122 a file in use right before the login is saved ends a phone's sign-in", 'SI15', WRITERSIWC,
     "guard looks < 5, let settled", "guard looks < 1, let settled", 'manager-signin'),
    ("TK123 a file in use when Briglia switches to the login leaves it unused", 'SI17', SIWCFLOW,
     "        for _ in 0..<3 {\n            guard case .failure = switched", "        for _ in 0..<0 {\n            guard case .failure = switched", 'manager-signin'),
    ("TK124 a phone's sign-in that is cancelled while its save waits is saved", 'SI18', SIWCFLOW,
     "                guard !own.isRevoked, await wait() else { return false }\n                return !own.isRevoked\n",
     "                guard !own.isRevoked, await wait() else { return false }\n                return true\n", 'manager-signin'),
    ("N192 a removal builds the replacement's settings from the basis read before its capture (C2 reverted)", 'RM12', SIGNIN,
     'switch Self.replacement(store: KeychainHelper.loadSnapshot(), excludingProfile: profile, excludingServer: serverID) {',
     'switch Self.replacement(store: store, excludingProfile: profile, excludingServer: serverID) {', 'manager-remove'),
    ("N193 a plan notice for the app chat is marked delivered when it was not written (held or failed: C3 reverted)", 'SN11', SIWCCM,
     'guard let phoneLink, phoneLink.sendBoundNotice(text, identity: identity) == .written else {',
     'guard let phoneLink, phoneLink.sendBoundNotice(text, identity: identity) != .refused else {', 'manager-siwcnotice'),
    ("N194 the invitation's flag is set when the invitation was not written (C3 reverted)", 'SN12', SIWCCM,
     'if phoneLink?.sendBoundNotice(text, identity: phone) == .written {', 'if phoneLink?.sendBoundNotice(text, identity: phone) != .refused {', 'manager-siwcnotice'),
    ("N195 a durable notice whose save failed is also kept by the host (the plan pass and the host's queue both send it)", 'SN13', SERVICE,
     '        case .unknown, .refused(.filesNotKnown), .refused(.storage):\n            boundNoticesDeferred += 1\n',
     '        case .unknown, .refused(.filesNotKnown), .refused(.storage):\n            keep(Kept(text: text, role: .assistant, only: nil, scope: usable() ? machine.map { Scope($0) } : nil))\n            boundNoticesDeferred += 1\n', 'manager-siwcnotice'),
    # Stage S10: files and voice notes.
    ("N200 a phone's URL may be plain http in production", 'FB1', BLOBT,
     '        guard parts.scheme == "https" else { throw parts.scheme == "http" ? Refusal.plaintext : Refusal.notAnAddress }\n',
     '        guard parts.scheme == "https" || parts.scheme == "http" else { throw Refusal.notAnAddress }\n', 'host-blobs'),
    ("N201 a literal private or loopback address in a phone's URL is not refused", 'FB2', BLOBT,
     '        if let literal = BlobAddress(literal: parts.host), literal.isForbidden { throw Refusal.forbiddenAddress }\n',
     '        if let literal = BlobAddress(literal: parts.host), literal.isForbidden, false { throw Refusal.forbiddenAddress }\n', 'host-blobs'),
    ('N202 a name that resolves to a private address is dialled', 'FB6', BLOBT,
     '            guard addresses.allSatisfy({ !$0.isForbidden }) else { throw Failure.forbiddenResolution }\n',
     '            guard addresses.allSatisfy({ !$0.isForbidden }) || true else { throw Failure.forbiddenResolution }\n', 'host-blobs'),
    ('N203 an IPv4-mapped IPv6 address escapes the IPv4 ranges', 'FB2', BLOBT,
     '        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {\n            return BlobAddress.forbiddenIPv4(Array(bytes[12..<16]))\n',
     '        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {\n            return false\n', 'host-blobs'),
    ('N204 a body over the cap is taken whole', 'FB7', BLOBT,
     '            guard body.count + buffer.readableBytes <= maximumBody else {\n',
     '            guard body.count + buffer.readableBytes <= maximumBody || true else {\n', 'host-blobs'),
    ('N205 a Content-Length over the cap is not refused from the header', 'FB8', BLOBT,
     '            if let length = head.headers.first(name: "Content-Length").flatMap(Int.init), length > maximumBody {\n',
     '            if let length = head.headers.first(name: "Content-Length").flatMap(Int.init), length > maximumBody, false {\n', 'host-blobs'),
    ("N206 an upload counts as taken whatever hash the host's descriptor names", 'FB12', BLOSSOM,
     '              let sha = descriptor["sha256"] as? String, LinkText.same(sha, sha256Hex) else {\n',
     '              let sha = descriptor["sha256"] as? String, !sha.isEmpty else {\n', 'host-blobs'),
    ('N207 a sent file is deleted from its hosts before every phone acknowledged it', 'FO4', BLOBS,
     '            if !owed {\n',
     '            if !owed || true {\n', 'manager-files'),
    ('N208 a file no phone owes any more is not deleted from its hosts', 'FO3', BLOBS,
     '            if !owed {\n                // Every upload is deleted, then the bytes and the record.\n                var all = true\n',
     '            if !owed {\n                // Every upload is deleted, then the bytes and the record.\n                var all = true\n                if true { continue }\n', 'manager-files'),
    ('N209 no 72-hour sweep while a phone still owes the file', 'FO5', BLOBS,
     '            for upload in record.uploads where !upload.gone && nowMS - upload.at > Self.sweepSeconds * 1_000 {\n',
     '            for upload in record.uploads where !upload.gone && nowMS - upload.at > Self.sweepSeconds * 1_000 * 100 {\n', 'manager-files'),
    ('N210 a swept file is never uploaded again for a phone that still owes it', 'FO5', BLOBS,
     '            guard presentOwer(record.mid), !record.inline,',
     '            guard presentOwer(record.mid), false, !record.inline,', 'manager-files'),
    ('N211 a file over 256 KB that no host takes goes through the relays anyway', 'FO8', BLOBS,
     '        guard sealed.stored.count <= BlossomClient.maximumInlineBytes else { return .failure(.noHost) }\n',
     '', 'manager-files'),
    ('N212 the 50 MB cap is not checked before the upload', 'FO10', SERVICE,
     '        guard data.count <= BlossomClient.maximumFileBytes else { try refuse(.tooLarge) }\n',
     '', 'manager-files'),
    ('N213 one upload key serves every host of a file', 'FO2', BLOBS,
     '            var entropy = SystemEntropy()\n            let key = LinkSecretKey.generate(entropy: &entropy)\n            // The key is written down before the host can hold anything.\n',
     '            let key = (try? LinkSecretKey(hex: String(repeating: "11", count: 32)))!\n            // The key is written down before the host can hold anything.\n', 'manager-files'),
    ('N214 an unreadable record file is overwritten by a send', 'FO12', BLOBS,
     '        guard case .known(var list) = records else { return .failure(.storage) }\n',
     '        var list: [Record] = { if case .known(let found) = records { return found }; return [] }()\n', 'manager-files'),
    ('N215 a send whose entry was never written is never cleaned up (it stays `sending`)', 'FO11', BLOBS,
     '        defer { sending.remove(sha) }\n',
     '', 'manager-files'),
    ('N216 a file is refused at the first URL whose bytes do not match, without trying the fallback', 'FN4', SERVICE,
     '                if let plain = try? BlobCipher.decrypt(stored, description: description) { return .plain(plain) }\n',
     '                if let plain = try? BlobCipher.decrypt(stored, description: description) { return .plain(plain) } else { return .refused("file_unavailable") }\n', 'manager-files-in'),
    ("N217 a file's declared size is not checked against the cap before it is fetched", 'FN6', SERVICE,
     '        if let size = description.encryptedSize, size > Int64(cap) { return .refused("too_large") }\n',
     '', 'manager-files-in'),
    ('N218 a file no host serves now is refused for good instead of `not_saved`', 'FN2', SERVICE,
     '        if transient { return .notNow }\n',
     '        if transient { return .refused("file_unavailable") }\n', 'manager-files-in'),
    ('N219 a URL the computer does not fetch counts as not reachable now (the phone resends it for ever)', 'FN16', SERVICE,
     '            case .refusedAddress:\n                refusedAddresses += 1\n',
     '            case .refusedAddress:\n                transient = true\n', 'manager-files-in'),
    ('N220 a voice note is not transcribed (it becomes a file)', 'FN9', PFILES,
     '        let isVoice = file.fileClass == .voice\n',
     '        let isVoice = file.fileClass == .voice && false\n', 'manager-files-in'),
    ('N221 a voice note that cannot be transcribed becomes an empty message, and the phone is not told', 'FN10', PFILES,
     '            case .failed(let notice):\n                return PhoneFileOutcome(outcome: .saved(.refused(code: "transcription")), notice: notice)\n',
     '            case .failed:\n                let message = Message(id: carrier, role: .user, content: "", timestamp: phoneCarrierStamp(), originChannel: PhoneLinkService.address)\n                return PhoneFileOutcome(outcome: await acceptPhoneMessage(message).outcome, notice: nil)\n', 'manager-files-in'),
    ("N222 a document's bytes are not stored before its carrier", 'FN1', PFILES,
     '            try PrivateStorage.writeAtomically(Data(file.bytes), to: documentsDirectory.appendingPathComponent(name), mode: 0o600)\n',
     '            if isPhoto { try PrivateStorage.writeAtomically(Data(file.bytes), to: documentsDirectory.appendingPathComponent(name), mode: 0o600) }\n', 'manager-files-in'),
    ('N223 a photo is not put in the images folder', 'FN3', PFILES,
     '            if isPhoto { try PrivateStorage.writeAtomically(Data(file.bytes), to: imagesDirectory.appendingPathComponent(name), mode: 0o600) }\n',
     '', 'manager-files-in'),
    ('N224 a file that names its text does not wait for it (it starts a turn of its own)', 'FN12', PFILES,
     '        if let of = file.attachedTo {\n',
     '        if let of = file.attachedTo, false {\n', 'manager-files-in'),
    ('N225 a file whose text never comes waits for ever', 'FN13', PFILES,
     '            guard now - entry.at >= Self.phoneMediaWindowSeconds, let carrier',
     '            guard false, now - entry.at >= Self.phoneMediaWindowSeconds, let carrier', 'manager-files-in'),
    ('N226 the carrier lookup does not look at the files waiting for their text', 'FN14', PHONE,
     '        if let waiting = lookupPhoneMedia(id) { return waiting }\n',
     '', 'manager-files-in'),
    ('N227 a waiting-files list that cannot be read is read as empty', 'FN15', PFILES,
     '        guard let list = readPhoneMedia() else { return .unreadable }\n',
     '        guard let list = readPhoneMedia() else { return nil }\n', 'manager-files-in'),
    ('N228 /deleteuserdata leaves the files that waited for their text', 'FN17', PERSISTENCE,
     '        if let problem = discardPhoneMediaAfterReplacement() { failures.append(problem) }\n',
     '', 'manager-files-in'),
    ('N229 doctor reports a file list that cannot be read as readable', 'FB13', LIFE,
     '        let readable = number("records") >= 0 && number("waiting_text") >= 0 && number("hosts") >= 0\n',
     '        let readable = true\n', 'host-blobs'),
    ('N230 `briglia phone blobs add` takes a plain http host (as https)', 'FB14', PHONECOMMAND,
     '            guard words.count == 2, let endpoint = try? BlobEndpoint(url: words[1]), endpoint.path == "/" else {\n',
     '            guard words.count == 2, let endpoint = (try? BlobEndpoint(url: words[1])) ?? (try? BlobEndpoint(url: words[1].replacingOccurrences(of: "http://", with: "https://"))), endpoint.path == "/" else {\n', 'host-blobs'),
    ("N231 a configuration made for a test or a lab reaches the network's file hosts", 'FB15', SERVICE,
     '        var blobEndpoint: @Sendable (String) -> BlobEndpoint? = { _ in nil }\n',
     '        var blobEndpoint: @Sendable (String) -> BlobEndpoint? = { try? BlobEndpoint(url: $0) }\n', 'host-blobs'),
    ("N232 the 13:31 shape: a configuration that does not override the default reaches the user's and the public file hosts (the network guard refuses it and the group's NG check fails)", 'NG', SERVICE,
     "        var blobEndpoint: @Sendable (String) -> BlobEndpoint? = { _ in nil }\n        /// Stage S10: the file hosts. By default none (a test or a lab:\n        /// a file goes through the relays or is refused). Nil: the\n        /// user's own, then the default list (production only).\n        var blobHosts: [String]? = []\n",
     "        var blobEndpoint: @Sendable (String) -> BlobEndpoint? = { try? BlobEndpoint(url: $0) }\n        /// Stage S10: the file hosts. By default none (a test or a lab:\n        /// a file goes through the relays or is refused). Nil: the\n        /// user's own, then the default list (production only).\n        var blobHosts: [String]?\n", 'host-exchange'),
    ("N233 the selftest leaves the network guard off (a selftest process could reach the network unnoticed)", 'FB16', CHANNELTEST,
     '        BlobHTTP.networkGuard = true\n', '        BlobHTTP.networkGuard = false\n', 'host-blobs'),
    ("N234 the network guard is on and still lets a host name be looked up", 'FB16', BLOBT,
     '        networkGuard && endpoint.usesTLS && resolverForTesting == nil && BlobAddress(literal: endpoint.host) == nil\n',
     '        false && networkGuard && endpoint.usesTLS && resolverForTesting == nil && BlobAddress(literal: endpoint.host) == nil\n', 'host-blobs'),
    # Stage S10 after the rebase onto S9b: a phone's file copied to the assistant's other phones (plan §5.2).
    ("N235 a phone's file is not copied to the assistant's other phones", 'FC1', SERVICE,
     '        if first, let audience, case .plain(let bytes) = fetched {\n',
     '        if false, first, let audience, case .plain(let bytes) = fetched {\n', 'manager-files-copy'),
    ("N236 the copy of a phone's file also goes back to the phone it came from", 'FC1', SERVICE,
     ' && !(except.map { LinkText.same($0.hex, device.key.hex) } ?? false)\n', '\n', 'manager-files-copy'),
    ("N237 the copy of a phone's file goes to a phone paired after the file arrived", 'FC4', SERVICE,
     '                audience[device.key.hex] == device.generation && ', '                true && ', 'manager-files-copy'),
    ("N238 the copy is posted to the phones of the audience as it was, not as they are now (a removed phone refuses the whole post)", 'FC5', SERVICE,
     '        let recipients = meant(current)\n',
     '        let recipients = audience.audience.keys.compactMap { try? LinkPublicKey(hex: $0) }.filter { !LinkText.same($0.hex, sender.hex) }\n',
     'manager-files-copy'),
    ("N239 a file that waits for its text is not reported as its first acceptance (never copied)", 'FC3', PFILES,
     '            return PhoneFileOutcome(outcome: .saved(.buffered), notice: nil, first: true)\n',
     '            return PhoneFileOutcome(outcome: .saved(.buffered), notice: nil, first: false)\n', 'manager-files-copy'),
    ("N240 a voice note's first acceptance is not reported (never copied)", 'FC4', PFILES,
     '                return PhoneFileOutcome(outcome: accepted.outcome, notice: nil, first: accepted.first)\n',
     '                return PhoneFileOutcome(outcome: accepted.outcome, notice: nil)\n', 'manager-files-copy'),
    ("N241 a document's first acceptance is not reported (never copied)", 'FC1', PFILES,
     '        let accepted = await acceptPhoneMessage(message)\n        return PhoneFileOutcome(outcome: accepted.outcome, notice: nil, first: accepted.first)\n    }\n',
     '        let accepted = await acceptPhoneMessage(message)\n        return PhoneFileOutcome(outcome: accepted.outcome, notice: nil)\n    }\n',
     'manager-files-copy'),
    ("N242 the copy is posted under another id than its record's: its uploads are deleted before the phone acknowledged it", 'FC6', SERVICE,
     'to: .devices(recipients), now: clock.now(), entropy: &entropy, messageID: mid,\n',
     'to: .devices(recipients), now: clock.now(), entropy: &entropy, messageID: nil,\n', 'manager-files-copy'),
    ("N243 the copy of a phone's file is marked as the assistant's", 'FC1', SERVICE,
     '                body, role: .user, typedOn: sender, to: .devices(recipients),',
     '                body, role: .assistant, typedOn: sender, to: .devices(recipients),', 'manager-files-copy'),
    ("N244 the copy of a phone's file does not say which phone it came from", 'FC1', SERVICE,
     'typedOn: sender, to: .devices(recipients)', 'typedOn: nil, to: .devices(recipients)', 'manager-files-copy'),
    ("N245 who a copy goes to is looked at after the file was taken, not as it was handed over", 'FC4', SERVICE,
     '            startMirror(bytes, mimeType: description.mimeType, from: item, for: audience, epoch: mine)\n',
     '            startMirror(bytes, mimeType: description.mimeType, from: item, for: machine.map { Scope($0) } ?? audience, epoch: mine)\n',
     'manager-files-copy'),
    # (S10, after chain d7fa7860) The two-argument carrier path's own guard, reached directly by savePhoneCarrier.
    ("N246 the plain carrier path takes a text during an update pause", 'RL3', PHONE,
     "        guard !admissionPaused, !isRestoringMind else { return (.uncertain, false) }\n",
     "        guard !isRestoringMind else { return (.uncertain, false) }\n", 'manager-latest'),
    ("N247 the plain carrier path takes a text during a memory replacement", 'RL7', PHONE,
     "        guard !admissionPaused, !isRestoringMind else { return (.uncertain, false) }\n",
     "        guard !admissionPaused else { return (.uncertain, false) }\n", 'manager-latest'),
    # The file intake's own guards (savePhoneFile, the window's pass), both halves each.
    ("N248 a phone's file is taken during an update pause", 'FN18', PFILES,
     "        guard !admissionPaused, !isRestoringMind else { return PhoneFileOutcome(outcome: .uncertain, notice: nil) }\n",
     "        guard !isRestoringMind else { return PhoneFileOutcome(outcome: .uncertain, notice: nil) }\n", 'manager-files-in'),
    ("N249 a phone's file is taken during a memory replacement", 'FN19', PFILES,
     "        guard !admissionPaused, !isRestoringMind else { return PhoneFileOutcome(outcome: .uncertain, notice: nil) }\n",
     "        guard !admissionPaused else { return PhoneFileOutcome(outcome: .uncertain, notice: nil) }\n", 'manager-files-in'),
    ("N250 the window's pass makes messages during an update pause", 'FN20', PFILES,
     "        guard !admissionPaused, !isRestoringMind, phoneIntakeIsOpen, let list = readPhoneMedia(), !list.isEmpty else { return }\n",
     "        guard !isRestoringMind, phoneIntakeIsOpen, let list = readPhoneMedia(), !list.isEmpty else { return }\n", 'manager-files-in'),
    ("N251 the window's pass makes messages during a memory replacement", 'FN21', PFILES,
     "        guard !admissionPaused, !isRestoringMind, phoneIntakeIsOpen, let list = readPhoneMedia(), !list.isEmpty else { return }\n",
     "        guard !admissionPaused, phoneIntakeIsOpen, let list = readPhoneMedia(), !list.isEmpty else { return }\n", 'manager-files-in'),
    # (S10, Codex round 1.) R1: an outgoing file and its caption are for the phones paired as it was handed
    # over, in that wipe generation.
    ("N252 a file sent to the app chat goes to every phone paired after its upload", 'FH2', SERVICE,
     'to: everyone ? .everyDevice : .devices(recipients)', 'to: .everyDevice', 'manager-files-held'),
    ("N253 what a send was for outlives a wipe", 'FH1', SERVICE,
     '        guard linkWipe == wipe else { return [] }\n', '', 'manager-files-held'),
    ("N254 a file's caption goes to every phone paired now", 'FH2', SERVICE,
     "            if !still.isEmpty, still.count == allowed.count + unchecked.count {", "            if true {", 'manager-files-held'),
    # R4: a URL is given out only once its accepted state is read back.
    ("N255 a URL whose accepted state was not saved is given out", 'FO13', BLOBS,
     '                guard acceptedOnDisk(sha, host: host, key: LinkHex.encode(key.secretBytes())) else { return .failure(.storage) }\n',
     '', 'manager-files'),
    # R2: the waiting list across a replacement.
    ("N256 waiting entries of before a replacement are read again", 'MF1', PFILES,
     '        return all.filter { ($0.epoch ?? 0) == current }', '        return all', 'manager-files-replace'),
    ("N257 an import that stops before it replaces anything loses the waiting files", 'MF5', PFILES,
     '        if !writePhoneMedia(kept) { warnPhoneMediaNotRestamped("the list could not be written") }\n', '', 'manager-files-replace'),
    ("N258 an import whose waiting list could not be deleted reports full success", 'MF6', PERSISTENCE,
     '        mindImportNote = discardPhoneMediaAfterReplacement()', '        _ = discardPhoneMediaAfterReplacement()', 'manager-files-replace'),
    # R3: the copy is made outside the receiving queue.
    ("N259 the copy of a phone's file is uploaded inside the receiving queue again", 'FH5', SERVICE,
     '            startMirror(bytes, mimeType: description.mimeType, from: item, for: audience, epoch: mine)\n',
     '            await mirrorFile(bytes, mimeType: description.mimeType, from: item, for: audience, epoch: mine)\n', 'manager-files-held'),
    # Note 7: after the sweep, uploaded again only for a present phone that owes it.
    ("N260 after the sweep a file is uploaded again while any phone is present", 'FC7b', SERVICE,
     "presentOwer: { !recipients($0).isEmpty }",
     "presentOwer: { _ in !present.isEmpty }", 'manager-files-copy'),
    ("N261 every paired phone is said to owe a file", 'FC7b', "BrigliaLink/Sources/BrigliaLink/AssistantLink.swift",
     '        return devices.filter { device in owed(to: device.key.hex).contains { OutboxEntry.belongs($0.id, to: messageID) } }.map(\\.key)',
     '        return devices.map(\\.key)', 'manager-files-copy'),
    # AGENTS.md: a phone's voice transcript is escaped.
    ("N262 a phone's voice transcript reaches the model unescaped", 'FN24', PFILES,
     'content: MarkerNeutralizer.escape(text), timestamp: phoneCarrierStamp(),', 'content: text, timestamp: phoneCarrierStamp(),', 'manager-files-in'),
    # Note 9: doctor shows the copies.
    ("N263 doctor leaves out the copies made and not made", 'FB13b', LIFE,
     '        if number("copies") > 0 || number("copies_lost") > 0 {', '        if false {', 'host-blobs'),
    # (S10, Codex round 2.) An unknown outcome of the phone wipe is not a proven abort: no restamp there.
    ("N264 a /deleteuserdata whose phone wipe may have committed makes its waiting files wait again (the window)", 'MF7', PERSISTENCE,
     '            // (Codex S10 round 2). The safe side; their bytes stay on disk.\n',
     '            // (Codex S10 round 2). The safe side; their bytes stay on disk.\n            restampPhoneMediaAfterAbortedReplacement(from: mediaEpoch)\n',
     'manager-files-replace'),
    ("N265 a /deleteuserdata whose phone wipe may have committed makes its waiting files wait again (a later text)", 'MF8', PERSISTENCE,
     '            // (Codex S10 round 2). The safe side; their bytes stay on disk.\n',
     '            // (Codex S10 round 2). The safe side; their bytes stay on disk.\n            restampPhoneMediaAfterAbortedReplacement(from: mediaEpoch)\n',
     'manager-files-replace'),

    # Stage S11: delivery supervision (the fallback to Telegram, pings, push registration, relays).
    ("N266 the fallback is never handed at its deadline", 'DH3', DELIVERY,
     '            let due = now.seconds >= record.deadline || early.contains(record.mid)\n',
     '            let due = now.seconds >= record.deadline + 1_000_000 || early.contains(record.mid)\n', 'host-delivery'),
    ("N267 a handed record stays in memory and is handed again at the next look", 'DH4', DELIVERY,
     '            attempt.remove(at: index)\n            list = attempt\n',
     '            list = attempt\n            index += 1\n', 'host-delivery'),
    ("N268 a reply to a phone is supervised like a Briglia-initiated message", 'DR1', SERVICE,
     '            try deliver(text, role: .assistant, only: nil, supervised: !PhoneDelivery.answeringPhone)\n',
     '            try deliver(text, role: .assistant, only: nil, supervised: true)\n', 'host-delivery'),
    ("N269 a phone's acknowledgement does not count as picking a message up", 'DR3', DELIVERY,
     '            return device.acknowledged >= recipient.number\n', '            return false\n', 'host-delivery'),
    ("N270 a fallback is handed with no Telegram paired", 'DH5', DELIVERY,
     '            guard telegram else {\n', '            guard telegram || !telegram else {\n', 'host-delivery'),
    ("N271 the fallback's switch is ignored", 'DH6', DELIVERY,
     '            if !rules.fallback || now.seconds >= record.deadline + PhoneDelivery.keepUnhandedSeconds {\n',
     '            if now.seconds >= record.deadline + PhoneDelivery.keepUnhandedSeconds {\n', 'host-delivery'),
    ("N272 the hand-over comes before its attempt is recorded (at least once instead of at most once)", 'DC1', DELIVERY,
     '            guard files.save(PhoneDeliveryDocument(records: attempt), PhoneSideFiles.deliveryFileName) else {\n                counts.notHanded += 1\n',
     '            hand(PhoneDelivery.fallbackText(record.text))\n            guard files.save(PhoneDeliveryDocument(records: attempt), PhoneSideFiles.deliveryFileName) else {\n                counts.notHanded += 1\n',
     'host-delivery'),
    ("N273 a record that says “handed” is kept at the start (a crash after the attempt hands it again)", 'DC2', DELIVERY,
     '        if handed > 0 {\n', '        if handed < 0 {\n', 'host-delivery'),
    ("N274 the records are not read back at a start (a restart loses every pending fallback)", 'DS1', DELIVERY,
     '        records = readRecords()\n', '        records = []\n', 'host-delivery'),
    ("N275 a record of before a wipe is handed after it when its removal failed", 'DW2', DELIVERY,
     '            if record.wipe != wipe {\n', '            if record.wipe != wipe && false {\n', 'host-delivery'),
    ("N276 `/deleteuserdata` leaves the supervised texts on disk", 'DW1', SERVICE,
     '            delivery.forgetRecords()\n            run(effects)\n', '            run(effects)\n', 'host-delivery'),
    ("N277 the 2-minute rule never fires", 'DE1', DELIVERY,
     '        early.insert(mid)\n        counts.early += 1\n', '        _ = mid\n', 'host-delivery'),
    ("N278 the 2-minute rule ignores what a relay accepted", 'DE2', SERVICE,
     '                    guard let self, !accepted, self.setsMade == mine, self.set === set else { return }\n',
     '                    guard let self, self.setsMade == mine, self.set === set else { return }\n                    _ = accepted\n', 'host-delivery'),
    ("N279 a present phone is pinged at once, before it had 5 seconds to acknowledge", 'PU11', DELIVERY,
     '                if isPresent(device, heard: heard[key], now: now) {\n', '                if false, isPresent(device, heard: heard[key], now: now) {\n', 'host-push'),
    ("N280 `presence` is not read (a phone in the background is treated as present)", 'PU3', DELIVERY,
     '        presenceState[device.hex] = state\n', '        _ = (device, state)\n', 'host-push'),
    ("N281 a present phone that does not acknowledge in 5 seconds is never pinged", 'PU4', DELIVERY,
     '                if looked.due { due.insert(key) }\n', '                _ = looked\n', 'host-push'),  # (S11 round 1: the deadline queue)
    ("N282 no coalescing: every entry of a burst is pinged", 'PU5', DELIVERY,
     '            if let last = lastPing[key], last.adding(seconds: rules.pingSpacingSeconds) > now {\n',
     '            if let last = lastPing[key], last.adding(seconds: rules.pingSpacingSeconds) > now, false {\n', 'host-push'),
    ("N283 after a restart what is still owed counts as already seen (nothing is pinged)", 'PU6', DELIVERY,
     '            let before = seen[key] ?? settled\n', '            let before = seen[key] ?? device.counter\n', 'host-push'),
    ("N284 `push_register` is answered ok without being saved", 'PU1', SERVICE,
     '            let ok = delivery.register(device: device, token: token, capability: capability, environment: environment, now: clock.now())\n',
     '            let ok = true\n            _ = (token, capability, environment)\n', 'host-push'),
    ("N285 a removed phone keeps its push registration", 'PU9', SERVICE,
     "        delivery.dropUnpaired(now, preserving: Set(link.delegatedAssociations.map { $0.device.hex }))\n", "        _ = now\n", 'host-push'),
    ("N286 a configuration made for a test or a lab has a push endpoint", 'PU0', SERVICE,
     '        var pushEndpoint: BlobEndpoint? = nil\n', '        var pushEndpoint: BlobEndpoint? = try? BlobEndpoint(url: "https://push.briglia.example/")\n', 'host-push'),
    ("N287 the shape of the S10 incident for pings: a configuration that does not override the default pings a public push endpoint (the network guard refuses it before any lookup and the group's NG check fails)", 'PU0', SERVICE,
     '        var pushEndpoint: BlobEndpoint? = nil\n', '        var pushEndpoint: BlobEndpoint? = try? BlobEndpoint(url: "https://push.briglia.example/")\n', 'host-push'),
    ("N288 the paired phones are not told a new relay set", 'RY1', SERVICE,
     '                } else if let message = try? ControlMessage(.relays, [\n', '                } else if false, let message = try? ControlMessage(.relays, [\n', 'host-relays'),
    ("N289 a removed address is let go at once, while a phone still uses it", 'RY2', SERVICE,
     '            for address in dropped where !state.kept.contains(where: { $0.reason == "announced" && $0.address == address }) {\n                state.kept.append(PhoneKeptRelay(reason: "announced", address: address, until: now.seconds + AssistantLink.retentionSeconds))\n',
     '            for address in dropped where !state.kept.contains(where: { $0.reason == "announced" && $0.address == address }) {\n                _ = address\n', 'host-relays'),  # (S11 round 2: the anchor names its loop; the stale branch has the same append)
    ("N290 the old address is never let go after the phones acknowledged the new set", 'RY3', SERVICE,
     '                return Self.settled(device) >= recipient.number\n', '                return Self.settled(device) >= recipient.number && false\n', 'host-relays'),
    ("N291 the phone does not adopt an announced relay set", 'RY6', PHONELINKLIB,
     '        if let adopted { next.relays = adopted }\n', '        if let adopted { _ = adopted }\n', 'host-relays'),
    ("N292 a relay change drops the addresses a removed phone is still owed (Codex S6)", 'RF1', SERVICE,
     '        if link.hasRemovedToTell(now: now) {\n            for address in dropped where !state.kept.contains(where: { $0.reason == "farewell" && $0.address == address }) {\n',
     '        if false, link.hasRemovedToTell(now: now) {\n            for address in dropped where !state.kept.contains(where: { $0.reason == "farewell" && $0.address == address }) {\n',
     'host-relays'),
    ("N293 a new code that moves the list drops what a removed phone is owed (plan §29 row 22)", 'RO1', SERVICE,
     '            guard keepForFarewells(dropping: saved.filter { !relays.contains($0) }, in: before) else { return .failure(.storage) }\n',
     '            _ = before\n', 'host-relays'),
    ("N294 a new code with no phone paired ignores the user's own list", 'RO2', SERVICE,
     '        let custom = delivery.relayState?.custom ?? false\n', '        let custom = false\n', 'host-relays'),
    ("N295 the relay list can be emptied", 'RJ2', SERVICE,
     '            guard !next.isEmpty else { return .failure(.empty) }\n', '', 'host-relays'),
    ("N296 a failed save of the relay state still changes the list", 'RJ4', SERVICE,
     '        guard delivery.saveRelayState(state) else {\n            relayChanges.refused += 1\n            return .failure(.storage)\n        }\n',
     '        _ = delivery.saveRelayState(state)\n', 'host-relays'),
    ("N297 the reply of a turn started by a phone falls back like a notice", 'TF3', MIDTURN,
     "                    try await PhoneDelivery.$answeringPhone.withValue(turnAnswersPhone(run: runId, trigger: userMessage)) {\n                        try await sendText(finalResponse, to: replyTo)\n",
     "                    try await PhoneDelivery.$answeringPhone.withValue(false) {\n                        try await sendText(finalResponse, to: replyTo)\n",
     'manager-fallback'),
    ("N298 the reply of a turn nobody asked for is taken for a reply (never falls back)", 'TF2', MDELIV,
     '        if let trigger, Self.isPhoneCarrier(trigger) { return true }\n', '        if trigger != nil || true { return true }\n', 'manager-fallback'),
    ("N299 the manager hands a fallback while Telegram is not paired", 'TF5', MDELIV,
     '        telegramAddress != nil && channels[.telegram] != nil\n', '        channels[.telegram] != nil\n', 'manager-fallback'),
    ("N300 `doctor` says nothing of the relays' health", 'TF8', LIFE,
     '        out += deliveryFindings(report["delivery"] as? [String: Any], relays: status["relays"] as? [String: Any])\n', '', 'manager-fallback'),
    # Stage S11: presence only from live deliveries (the relay's end-of-stored marker), S10's catch-up finding.
    ("N301 every delivered wrap counts as live again (backlog makes a gone phone present)", 'LV1', "TelegramConcierge/Services/PhoneLink/RelaySet.swift",
     "inbox.push(.wrap(event, relay: index, live: caughtUp[index]), route: liveRoutes[index])", "inbox.push(.wrap(event, relay: index, live: true), route: liveRoutes[index])", 'host-presence'),
    ("N302 the link marks a phone heard from a backlog wrap", 'LV1', SERVICE,
     "                if live, link.devices.contains(where: { LinkText.same($0.key.hex, opened.signer.hex) }) {\n                    let hex = opened.signer.hex\n",
     "                if link.devices.contains(where: { LinkText.same($0.key.hex, opened.signer.hex) }) {\n                    let hex = opened.signer.hex\n", 'host-presence'),
    ("N303 the marker read backwards: live wraps are taken for backlog (a phone that is there never becomes present)", 'LV5', "TelegramConcierge/Services/PhoneLink/RelaySet.swift",
     "inbox.push(.wrap(event, relay: index, live: caughtUp[index]), route: liveRoutes[index])", "inbox.push(.wrap(event, relay: index, live: !caughtUp[index]), route: liveRoutes[index])", 'host-presence'),
    ("N304 a relay that never sends its marker makes the phone present (backlog counted after a while)", 'LV3', "TelegramConcierge/Services/PhoneLink/RelaySet.swift",
     "inbox.push(.wrap(event, relay: index, live: caughtUp[index]), route: liveRoutes[index])", "inbox.push(.wrap(event, relay: index, live: caughtUp[index] || delivered[index] > 2), route: liveRoutes[index])", 'host-presence'),
    ("N305 after a restart a gone phone waits the present phone's 5 seconds before its wake ping", 'LV4', SERVICE,
     "                if live, link.devices.contains(where: { LinkText.same($0.key.hex, opened.signer.hex) }) {\n                    let hex = opened.signer.hex\n",
     "                if link.devices.contains(where: { LinkText.same($0.key.hex, opened.signer.hex) }) {\n                    let hex = opened.signer.hex\n", 'host-presence'),
    ("N306 `/status` and `doctor` call a phone connected from its backlog", 'LP1', "TelegramConcierge/Services/PhoneLink/RelaySet.swift",
     "inbox.push(.wrap(event, relay: index, live: caughtUp[index]), route: liveRoutes[index])", "inbox.push(.wrap(event, relay: index, live: true), route: liveRoutes[index])", 'manager-presence'),
    ("N307 S10's sweep uploads a gone phone's file again because its backlog was served", 'LP2', SERVICE,
     "                if live, link.devices.contains(where: { LinkText.same($0.key.hex, opened.signer.hex) }) {\n                    let hex = opened.signer.hex\n",
     "                if link.devices.contains(where: { LinkText.same($0.key.hex, opened.signer.hex) }) {\n                    let hex = opened.signer.hex\n", 'manager-presence'),
    # Stage S11: the record file read again after a failed removal.
    ("N308 after a failed removal of the record file the supervisor never reads it again (nothing is supervised until a restart)", 'DW4', SERVICE,
     '        delivery.reloadRecordsIfUnknown()\n', '', 'host-delivery'),
    ("N309 a record file that cannot be read is taken for empty when it is read again", 'DC4', DELIVERY,
     '        guard records == nil, let read = readRecords() else { return }\n        records = read\n',
     '        guard records == nil else { return }\n        records = readRecords() ?? []\n', 'host-delivery'),
    # Stage S11: a failed DELETE of an upload backs off (PhoneBlobs.deleteRetries).
    ("N310 a failed DELETE is tried again at the next tick (no backoff)", 'BD1', BLOBS,
     '        retry.next = nowMS + Self.deleteBackoffSeconds[min(retry.failures, Self.deleteBackoffSeconds.count) - 1] * 1_000\n',
     '        retry.next = nowMS\n', 'host-blobs'),
    ("N311 past the horizon no DELETE goes out before the backoff's time (the final DELETE is missing)", 'BD3', BLOBS,
     '        return pastHorizon(upload, nowMS) && !retry.finalTried\n', '        return false\n', 'host-blobs'),
    ("N312 the retry times outlive the PhoneBlobs that kept them (after a restart nothing goes out at once)", 'BD6', BLOBS,
     '    private(set) var deleteRetries: [String: DeleteRetry] = [:]\n',
     '    nonisolated(unsafe) static var sharedRetries: [String: DeleteRetry] = [:]\n'
     '    var deleteRetries: [String: DeleteRetry] { get { Self.sharedRetries } set { Self.sharedRetries = newValue } }\n', 'host-blobs'),
    ("N313 the sweep's DELETE of a file a phone still owes ignores the backoff", 'BD4', BLOBS,
     '                guard deleteDue(record.sha, upload, nowMS) else { continue }\n', '', 'host-blobs'),
    # (After chain 13dccf96) N208's mutation, witnessed on the normal path (FO3b: no DELETE refused).
    ('N314 a file no phone owes any more is not deleted from its hosts (the normal path, no refusal before)', 'FO3b', BLOBS,
     '            if !owed {\n                // Every upload is deleted, then the bytes and the record.\n                var all = true\n',
     '            if !owed {\n                // Every upload is deleted, then the bytes and the record.\n                var all = true\n                if true { continue }\n', 'manager-files'),
    # Codex S11 round 1 (review b35725ed): R1 an uncertain relay-list write.
    ("N315 a failed list save whose file reads back the new list is taken for a refusal (the state rolled back)", 'RU1', SERVICE,
     '                relayChanges.taken += 1\n                outcome = .success(next)\n',
     '                _ = delivery.saveRelayState(previous)\n                outcome = .failure(.storage)\n', 'host-relays'),
    ("N316 a failed list save whose file cannot be read back rolls the state back (the old relay no longer kept, no announcement)", 'RU2', SERVICE,
     '            default:\n                outcome = .failure(.notKnown)\n',
     '            default:\n                _ = delivery.saveRelayState(previous)\n                outcome = .failure(.notKnown)\n', 'host-relays'),
    ("N317 while the list cannot be read the upkeep takes it for empty (the waiting announcement and what it keeps end)", 'RU5', SERVICE,
     '        guard let list = relayAddresses() else { return }\n', '        let list = relayAddresses() ?? []\n', 'host-relays'),
    ("N318 an announcement that names another list than the one saved never ends (an uncertain change is never settled back)", 'RU3', SERVICE,
     '            if announcement.set.map(canonicalRelay) != list.map(canonicalRelay) {\n', '            if false {\n', 'host-relays'),  # (S11 round 2: the stale branch of its own)
    # R2 the farewell retention.
    # N319 RETIRED in S11 Codex round 2 (its number is not reused). It removed `keepForRemoval()` in `unpair`;
    # that helper is gone: one per-pass rule in `upkeepRelays` (farewell addresses from the link's removal
    # records, every pass) replaced it and the conversion (coordinator's decision). N320, N332, N333, N335
    # cover the rule; RK6 still witnesses the extension past the change's 30 days.
    ("N320 a kept address is not made a farewell address while a removed phone is still told (the per-pass rule)", 'RK7', SERVICE,
     '        if tell {\n            let until = now.seconds + AssistantLink.retentionSeconds\n',
     '        if false {\n            let until = now.seconds + AssistantLink.retentionSeconds\n', 'host-relays'),  # (S11 r2: re-aimed at the per-pass rule)
    # N321 RETIRED in S11 Codex round 2 (its number is not reused). It made `keepForRemoval`'s farewell count
    # from the relay change; that helper is gone, and a farewell address now has no date while a removed phone
    # is still told: N332 (RK8) is that rule's planted bug, RK5 still witnesses the 29-day case.
    # R3 a kept text for the phones it was for: one entry.
    ("N322 a kept text split among its phones is written once per phone again (two records, two fallbacks)", 'SF1', SERVICE,
     "                var narrowed = next\n                narrowed.devices = meant.map(\\.key)\n                held.insert(narrowed, at: index)\n                continue\n",
     "                held.insert(contentsOf: meant.map {\n                    Kept(text: next.text, role: next.role, only: $0.key, scope: scope, typedOn: next.typedOn, supervised: next.supervised)\n                }, at: index)\n                continue\n", 'host-delivery'),
    ("N323 the narrowed text is posted to every phone (the phone paired since gets it)", 'SF5', SERVICE,
     'to: only.map { .only($0) } ?? devices.map { .devices($0) } ?? .everyDevice,', 'to: only.map { .only($0) } ?? .everyDevice,', 'host-delivery'),
    # R4 the wake deadlines.
    ("N324 a later entry moves the present phone's deadline (the older entry waits for the newer one's 5 seconds)", 'PW1', DELIVERY,
     '                    checkAt[key] = Self.addDeadline(checkAt[key] ?? [], number: device.counter, at: now.adding(seconds: rules.acknowledgeSeconds))\n',
     '                    checkAt[key] = [(now.adding(seconds: rules.acknowledgeSeconds), device.counter)]\n', 'host-push'),
    ("N325 the full deadline queue moves its newest slot to the later deadline (an overflow pings later)", 'PW3', DELIVERY,
     '            out[out.count - 1].number = max(out[out.count - 1].number, number)\n',
     '            out[out.count - 1] = (at, max(out[out.count - 1].number, number))\n', 'host-push'),
    ("N326 the full deadline queue drops a later entry (nothing watches it)", 'PW3', DELIVERY,
     '            out[out.count - 1].number = max(out[out.count - 1].number, number)\n', '            _ = number\n', 'host-push'),
    ("N327 an acknowledged entry's deadline still makes the phone due", 'PW3', DELIVERY,
     '        var left = deadlines.filter { $0.number > settled }\n', '        var left = deadlines\n', 'host-push'),
    # Codex S11 round 1 note: the DELETE retry time counts from the outcome.
    ("N328 the DELETE retry time counts from the pass's start (a slow refusal is asked again too early)", 'BD7', BLOBS,
     '                    noteDelete(record.sha, upload, ok: ok, now())\n', '                    noteDelete(record.sha, upload, ok: ok, nowMS)\n', 'host-blobs'),
    # Codex S11 round 2 (review 5f3ff05d): R2-1 an uncertain later change keeps an earlier migration.
    ("N329 settling a stale announcement drops every announced address (the earlier migration's too)", 'RU6', SERVICE,
     '                state.kept.removeAll { $0.reason == "announced" && saved.contains(canonicalRelay($0.address)) }\n',
     '                state.kept.removeAll { $0.reason == "announced" }\n', 'host-relays'),
    ("N330 a stale announcement is never made again for the saved list (what an earlier migration kept ends with it)", 'RU6', SERVICE,
     '                if !link.devices.isEmpty, state.kept.contains(where: { $0.reason == "announced" }) {\n',
     '                if false {\n', 'host-relays'),
    ("N331 the announcement made again names the stale list instead of the saved one", 'RU7', SERVICE,
     'version: state.version, set: list, phones: nil)', 'version: state.version, set: announcement.set, phones: nil)', 'host-relays'),
    ("N336 the announcement made again keeps the stale version (not higher)", 'RU6b', SERVICE,
     '                    state.version += 1\n                    state.announcement = PhoneRelayAnnouncement(mid: LinkHex.encode(entropy.nextBytes(8)), version: state.version, set: list,',
     '                    state.announcement = PhoneRelayAnnouncement(mid: LinkHex.encode(entropy.nextBytes(8)), version: state.version, set: list,', 'host-relays'),
    # R2-2 the farewell retention, one per-pass rule from the link's removal records.
    ("N332 a farewell address ends by its date while a removed phone is still told", 'RK8', SERVICE,
     '            kept.reason == "farewell" ? !tell : (kept.until <= now.seconds || (kept.reason == "announced" && !announced))\n',
     '            kept.until <= now.seconds || (kept.reason == "farewell" && !tell) || (kept.reason == "announced" && !announced)\n', 'host-relays'),
    ("N333 the per-pass rule waits for the announcement to end (an address expires while it is pending)", 'RK9', SERVICE,
     '        if tell {\n            let until = now.seconds + AssistantLink.retentionSeconds\n',
     '        if tell, state.announcement == nil {\n            let until = now.seconds + AssistantLink.retentionSeconds\n', 'host-relays'),
    ("N335 a farewell address is dialled only by its date (kept but not listened on)", 'RK8', SERVICE,
     'where (kept.until > now.seconds || (kept.reason == "farewell" && tell)) && !out.contains(kept.address) {',
     'where kept.until > now.seconds && !out.contains(kept.address) {', 'host-relays'),
    # R2-3 a text read back as written after an outbox-save error is supervised.
    ("N334 a supervised text read back as written gets no record (no fallback)", 'SF6', SERVICE,
     '            if supervised { superviseWritten(text, mid: chosen, before: before, in: recovered, rumors: []) }\n', '', 'host-delivery'),
    # Phone polish Part A: the push endpoint (§2) and the relay default (§3a).
    ("N337 the release has no push endpoint again", 'PU0', DELIVERYFILE,
     'static let productionPushEndpoint: String? = "https://briglia-push.permaevidence.workers.dev"',
     'static let productionPushEndpoint: String? = nil', 'host-push'),
    ("N338 the push address may be an IP literal", 'PP1', DELIVERYFILE,
     '              BlobAddress(literal: endpoint.host) == nil, endpoint.host.contains(".") else { return nil }',
     '              endpoint.host.contains(".") else { return nil }', 'host-push'),
    ("N339 the push address may carry a path", 'PP1', DELIVERYFILE,
     'guard let endpoint = try? BlobEndpoint(url: text), endpoint.usesTLS, endpoint.port == 443, endpoint.path == "/",',
     'guard let endpoint = try? BlobEndpoint(url: text), endpoint.usesTLS, endpoint.port == 443,', 'host-push'),
    ("N340 a damaged override reads as no override (not said)", 'PP2', DELIVERYFILE,
     '            return .unusable("\\(pushOverrideFileName) is damaged")', '            return .none', 'host-push'),
    ("N341 a capability day with a leading zero is pinged", 'PP3', DELIVERYFILE,
     ', day.count == 1 || day[0] != 0x30 else { return false }', ' else { return false }', 'host-push'),
    ("N342 a capability MAC with its unused bits set is pinged", 'PP3', DELIVERYFILE,
     '        return lastValue & 0b11 == 0\n', '        return lastValue >= 0\n', 'host-push'),
    ("N343 registrations not in the Worker's shape are pinged", 'PP4', DELIVERYFILE,
     '            guard PhoneDelivery.pingable(registration) else {', '            guard PhoneDelivery.pingable(registration) || true else {', 'host-push'),
    ("N344 a registration not in the Worker's shape is counted at every look", 'PP4', DELIVERYFILE,
     '                if unpingable.insert(identity).inserted { counts.registrationsUnpingable += 1 }',
     '                unpingable.insert(identity); counts.registrationsUnpingable += 1', 'host-push'),
    ("N345 the default relay set names the dead relay again", 'PR1b', DELIVERYCM,
     '        return lab.isEmpty ? phoneReleaseDefaultRelays : lab', '        return lab.isEmpty ? LinkRelays.defaults : lab', 'host-relays'),
    # 0.2.74: LV1/LV4 stop the phone only once a relay took the text's own
    # wrap. The wait must not make LV1 vacuous: a host that drops what the
    # relays serve from their backlog after a restart is still caught.
    ("N346 after a restart the link drops every backlog wrap (a text the phone sent while the computer was off is never taken)", 'LV1', SERVICE,
     '        case .wrap(let wrap, let relay, let live):\n',
     '        case .wrap(let wrap, let relay, let live):\n            guard live else { return }\n', 'host-presence'),
    # --stop-after needs enough of the assertion name to skip earlier RG18f/RG18j checks.
    ("X81-R1a existing evidence short-circuits the session before it repairs the missing relay identity",
     "RG18f missing relay state, same owner", SERVICE,
     "            record = stored\n",
     "            if stored.entries.contains(entry) { return }\n"
     "            record = stored\n", "manager-guards"),
    # The guard must refuse before the next session. Repairing here bypasses the
    # outbox, outstanding announcement, current pairing and loss checks in confirm.
    ("X81-R1b checking relay availability rewrites a malformed identity before a qualifying session",
     "RG18f malformed identity in relay state, same owner", SERVICE,
     "        ReachRule.savedRelayUsable(disk.loadRelays(), accepts: { configuration.endpoint($0) != nil })",
     "        let files = PhoneSideFiles(directory: disk.directory)\n"
     "        if let saved = files.load(PhoneRelayStateDocument.self, PhoneSideFiles.relayStateFileName, empty: PhoneRelayStateDocument()),\n"
     "           let id = saved.id, !ConversationManager.validPairingID(id), let state = delivery.relayState {\n"
     "            _ = delivery.saveRelayState(state)\n"
     "        }\n"
     "        return ReachRule.savedRelayUsable(disk.loadRelays(), accepts: { configuration.endpoint($0) != nil })", "manager-guards"),
    ("X81-R3a a wipe leaves losses from the previous generation active in memory",
     "RG18j a wipe with a loss still in memory", S + "PhoneLink/PhoneLinkIdentity.swift",
     "        return Set((known[key(directory)] ?? [:]).filter { $0.value == wipe }.keys)",
     "        return Set((known[key(directory)] ?? [:]).keys)", "manager-guards"),
    # Several assistants (2026-12-24): what cannot be read just now is no
    # "no", and a reset of the phone link is for every assistant.
    ("TK1 a list of phones that cannot be read now counts as a list without phones: what is sent then is lost", 'AM1', SERVICE,
     "            let inherited = link.delegatedDevices\n            return (link.devices, inherited.isEmpty || authority?.view() != nil ? [] : inherited)\n",
     "            return (link.devices, [])\n", 'phone-access-moments'),
    ("TK2 a running request is ended as one of a removed phone while the list cannot be read", 'AM2', SERVICE,
     "        let now = allowed + unchecked\n", "        let now = allowed\n        _ = unchecked\n", 'phone-access-moments'),
    ("TK3 a setting saved while the first assistant is off cuts the phones off from the other assistants", 'AM5', MEMBERSHIP,
     "        return key.hex == record.computer\n", "        return false && key.hex == record.computer\n", 'phone-access-moments'),
    ("TK4 a phone is told that it was removed when its AI change only met a busy file", 'AM9', PICKERSERVICE,
     ("            guard pairingValid(access.authority) else { throw refusal(.revoked) }\n",
      "        guard authorized(access.scope, access.authority) else { throw refusal(.revoked) }\n"),
     ("            guard pairingValid(access.authority) else { throw Refusal(.revoked) }\n",
      "        guard authorized(access.scope, access.authority) else { throw Refusal(.revoked) }\n"), 'phone-access-moments'),
    ("TK5 a waiting AI change is dropped although it cannot be told whether its phone was removed", 'AM10', SETTINGSWRITER,
     "intent.phone != nil, intent.authority.validity() == .revoked {", "intent.phone != nil, intent.authority.validity() != .valid {",
     'phone-access-moments'),
    ("TK6 another assistant that runs does not follow a reset and keeps the phone of before", 'CR2', SERVICE,
     "        if computerWasReset || cutOff {\n", "        if cutOff {\n", 'host-computer-reset'),
    ("TK7 an assistant that was off since an older version keeps the phone of before a reset", 'AM8', MEMBERSHIP,
     "            do { if try File.info(mark) == nil { try File.write(Data(last.utf8), mark) } } catch {}\n",
     "            _ = (mark, last)\n", 'phone-access-moments'),
    ("TK8 a reset that was cut off is not finished at the next start", 'AM7', SERVICE,
     "cutOff = publisher?.resetWasCutOff(key.publicKey) == true", "cutOff = false && publisher?.resetWasCutOff(key.publicKey) == true",
     'phone-access-moments'),
    ("TK9 a reset that did not finish already removes the phones of the other assistants", 'CR1', MEMBERSHIP,
     "        if try File.info(main.pairings) != nil { _ = try main.current() }\n", "", 'host-computer-reset'),
    # (Composite: the right is checked in the pairing files AND by the
    # request itself, and either one alone still stops a removed phone.)
    ("TK10 a phone that is removed halfway still gets its new assistant (both looks at its right gone: composite)", 'AC6', LIFECYCLE,
     ("                guard context.validity.isValid, context.pairingGeneration > 0,",
      "            guard !Task.isCancelled, try authorized(caller, computer) else { throw Refusal(.revoked) }\n"),
     ("                guard context.pairingGeneration > 0,", ""), 'phone-assistant-changes'),
    ("TK11 a change that a crash left half done is not settled at the next start", 'AC-K1', PHONEASSISTANTS,
     "                try service.settle(access: access)\n", "                _ = access\n", 'phone-assistant-changes'),
    ("TK12 the phone is never told that a task ended", 'WT1', SERVICE,
     "        guard let working, working != workSaid, workLook == nil,",
     "        guard let working, working, working != workSaid, workLook == nil,", 'manager-status'),
    ("TK13 the end of a task is told at once (the bar flickers between two tasks)", 'WT2', SERVICE,
     "            if !now { try? await Task.sleep(nanoseconds: 1_000_000_000) }\n", "", 'manager-status'),
    ("TK14 a quiet phone with its app open is not told", 'WT3', SERVICE,
     " where isConnected(device.key) || delivery.isOpen(device.key) {", " where isConnected(device.key) {", 'manager-status'),
    ("TK15 a phone that connected in the middle of a task is not told that it ended", 'WT4', SERVICE,
     "    private var workSaid: Bool?\n", "    private var workSaid: Bool? = false\n", 'manager-status'),
    ("TK16 another assistant takes a list it cannot read just now for a removed phone", 'AM11', S + "UpgradeAuthority.swift",
     "lockOwnStore: false) else { return .unknown }", "lockOwnStore: false) else { return .revoked }", 'phone-access-moments'),
    ("TK17 a change that was open when the phone link was reset blocks every later one", 'AC13', CHANGEJOURNAL,
     "                  Directory.validGeneration(saved.generation), let number = doc.directory else",
     "                  saved.computer == access.computer.hex,\n"
     "                  Directory.validGeneration(saved.generation), let number = doc.directory else", 'phone-assistant-changes'),
    ("TK63 a change that was open when the phone link was reset waits for the next phone", 'AC13', PHONEASSISTANTS,
     "            } catch MachineDirectory.Failure.missingKey {\n", "            } catch MachineDirectory.Failure.phoneReset {\n", 'phone-assistant-changes'),
    ("TK18 a phone cannot rename an assistant that is running", 'OR17', PHONEASSISTANTS,
     "        if request.operation.action.kind == .edit, MemberEntry.current != nil { rename = try? await owner.liveRename() }\n",
     "        rename = nil\n", 'host-own-runner'),
    ("TK19 a change whose outcome is open waits for the next request", 'AC15', PHONEASSISTANTS,
     "            settleAssistantChanges()\n            throw error\n", "            throw error\n", 'phone-assistant-changes'),
    ("TK20 another assistant takes changes of the assistants from its own phone", 'AC11', SERVICE,
     "            return membership == nil && device.association == nil\n", "            return device.association == nil\n",
     'phone-assistant-changes'),
    ("TK40 the AI choices are read once, and what is in the way for a moment ends the question", 'OR25', SERVICE,
     "            guard DispatchTime.now() < deadline, left < Self.sendings else { break }\n            try? await Task.sleep(nanoseconds: 150_000_000)\n        }\n        if obstacle",
     "            guard deadline < DispatchTime.now(), left < Self.sendings else { break }\n            try? await Task.sleep(nanoseconds: 150_000_000)\n        }\n        if obstacle", 'host-own-runner'),
    ("TK52 an answer that is wrongly reported as not sent is sent again until the time is up", 'OR32', SERVICE,
     ("            for await taken in reports { return taken }\n            return nil\n", "    private static let sendings = 2\n"),
     ("            return false\n", "    private static let sendings = 99\n"), 'host-own-runner'),
    ("TK41 a phone's question is refused while the list of assistants is written", 'OR24', SERVICE,
     "        for look in 0...40 {\n            let done", "        for look in 40...40 {\n            let done", 'host-own-runner'),
    ("TK55 a waiting AI choice is dropped when anything else is saved in the settings", 'PW34', S + "Settings/SettingsModel.swift",
     "        guard choice else { return SettingsDigest.ofStore(store) }\n",
     "        guard choice, store.isEmpty else { return SettingsDigest.ofStore(store) }\n", 'host-picker-writer'),
    ("TK54 an AI choice or a new connection that meets a file in use is not tried again", 'OR34', SERVICE,
     "            while canWait(attempt, result), DispatchTime.now() < deadline {\n",
     "            while false, canWait(attempt, result), DispatchTime.now() < deadline {\n", 'host-own-runner'),
    ("TK42 a phone that got no AI choices is never told that they can be read again", 'OR27', SERVICE,
     "        giveChoiceHints()\n        unplugIfIdle()\n", "        unplugIfIdle()\n", 'host-own-runner'),
    ("TK43 a waiting AI choice is thrown away when the assistant knows the phone through the first one", 'OR28', S + "UpgradeAuthority.swift",
     "(stored.devices + through).first(where: { $0.key.hex == device })", "stored.devices.first(where: { $0.key.hex == device })", 'host-own-runner'),
    # A chain of processes: it ends at the first check that fails.
    ("TK44 a change of Telegram, the menu or Terminal that a crash cut off stays half done", 'AX-K2', PHONEASSISTANTS,
     "            try ProfileLifecycle.finishInterrupted()\n", "            true\n", 'assistant-change-interrupted'),
    ("TK45 another assistant's new name before the next start leaves a finished change open for good", 'AX-K8', CHANGEJOURNAL,
     "guard clock.number > record.base else", "guard clock.number == record.base + 1 else", 'assistant-change-interrupted'),
    ("TK46 the first list after a start can have a lower number than a phone has seen", 'AX-K1', S + "MachineDirectory.swift",
     "if returned || starting { Self.resume(&doc) }", "if returned { Self.resume(&doc) }", 'assistant-change-interrupted'),
    ("TK47 an assistant that has not run since version 0.2.86 hides the whole list", 'AX-K1', "TelegramConcierge/CLI/DirectoryObservations.swift",
     "                    key = try extra.unprovenKey()\n", "                    throw error\n", 'assistant-change-interrupted'),
    ("TK48 a half deleted assistant becomes active again when its deletion is refused", 'AX4', "TelegramConcierge/CLI/ProfilesCommand+Lifecycle.swift",
     "d.records[i].state = prior.state", 'd.records[i].state = "active"', 'assistant-change-interrupted'),
    ("TK49 a file of a deleted assistant that could not be removed stays for good", 'AX7', PHONEASSISTANTS,
     "        Task.detached(priority: .utility) { AssistantFolders.removeLeftovers() }\n", "", 'assistant-change-interrupted'),
    ("TK50 a missing record of the last finished change blocks every later one", 'AX1', CHANGEJOURNAL,
     "} catch where witness.phase == .applied && ", "} catch where witness.phase == .erasing && ", 'assistant-change-interrupted'),
    ("TK51 an assistant is deleted together with the files that another one keeps in its folder", 'AX3', "TelegramConcierge/CLI/AssistantControl.swift",
     "        if let home = AssistantFolders.of(profile)", "        if false, let home = AssistantFolders.of(profile)", 'assistant-change-interrupted'),
    ("TK70 the first assistant loses its phones while another one hangs in a look at the list", 'AM15', STORE,
     "held = file == .pairings && concernsOthers(bytes)", "held = file == .pairings", 'phone-access-moments'),
    ("TK75 a pairing code that ends while another assistant hangs cuts the first one off from its phones", 'AM15', STORE,
     "(code(new) != nil && code(new) != code(old))", "code(new) != code(old)", 'phone-access-moments'),
    ("TK71 a phone is paired while another assistant is looking at who is paired", 'AM16', STORE,
     "held = file == .pairings && concernsOthers(bytes)", "held = file == .pairings && bytes.isEmpty", 'phone-access-moments'),
    ("TK72 an assistant's answer waits for the settings of the first one", 'AM1', MEMBERSHIP,
     "        let (record, membership) = try main.current()\n",
     "        if let url = main.storeLock { locks.append(try File.lock(url)) }\n        let (record, membership) = try main.current()\n",
     'phone-access-moments'),
    ("TK73 deleting a suspended assistant waits for the locks that it keeps", 'AX9', "TelegramConcierge/CLI/AssistantLifecycle.swift",
     "if previous == nil, op.action.kind == .delete, Self.suspended(op.target) {", "if previous == nil, op.action.kind == .delete, false {",
     'assistant-change-interrupted'),
    ("TK74 turning a suspended assistant off ends it much later, when it goes on", 'AX10', "TelegramConcierge/CLI/ProfilesCommand+Lifecycle.swift",
     "            if isSuspended(entry) { return .failed(suspended(shown)) }\n", "", 'assistant-change-interrupted'),
    ("TK53 a change is refused for good while somebody reads the list of assistants", 'AC18', "TelegramConcierge/CLI/AssistantChanges.swift",
     "        case let error as AssistantRegistry.RegistryError: return error.isBusy\n", "", 'phone-assistant-changes'),
    ("TK56 a new connection that ends as busy cannot be noted, and the phone hears nothing", 'OL30', S + "PhoneLink/PhoneEnrollmentCoordinator.swift",
     "        let kept = try decision.result.code == .busy ? AssistantOperationResult(for: operation, code: .unavailable) : decision.result\n",
     "        let kept = decision.result\n", 'host-operation-ledger'),
    ("TK57 a claim that met a store in use has used up its only try", 'OL29', S + "PhoneLink/PhoneOperationGuard.swift",
     ("        var proposed: Entry?\n        let answer: PhoneEnrollmentClaim",
      "            let first = !attempted\n            attempted = true\n            begins()\n"),
     ("        let first = !attempted\n        attempted = true\n        begins()\n        var proposed: Entry?\n        let answer: PhoneEnrollmentClaim", ""),
     'host-operation-ledger'),
    ("TK58 an AI choice that was cut off never ends for the phone", 'PW11', S + "Settings/PhonePickerJournal.swift",
     "        return .expired\n", "        throw DeniedJournal()\n", 'host-picker-writer'),
    ("TK80 a look at the open requests throws away the answer of a choice that is over", 'PW40', SERVICE,
     "                    || !recentlyHeard(entry.device) {\n                    picker.lifetime.revoke()\n",
     "                    || !recentlyHeard(entry.device) {\n                    picker.lifetime.revoke()\n                    entry.validity.revoke()\n",
     'host-picker-writer'),
    ("TK81 a list of phones that is being written makes the outcome of a choice unknown", 'PW40', SERVICE,
     "                   authority?.busy == true { return nil }\n", "                   authority?.busy == nil { return nil }\n", 'host-picker-writer'),
    ("TK82 a choice that stopped before any change is told as unknown", 'PW13.0', S + "Settings/SettingsWriter+PhonePicker.swift",
     "guard request.start.begun, let known = try? journal.ended() else { throw error }",
     "guard !request.start.begun, let known = try? journal.ended() else { throw error }", 'host-picker-writer'),
    ("TK83 a request whose save ended before its page was written closes that page for good", 'OA30', S + "PhoneLink/PhoneOperationStore.swift",
     "guard heads[number].isEmpty || heads[number] == Store.allocated else", "guard heads[number].isEmpty else", 'host-operation-activation'),
    ("TK84 a request whose save ended before its page was written hides the list for good", 'OA29', S + "PhoneLink/PhoneOperationInstallation.swift",
     "guard head == Store.allocated else", "guard head.isEmpty else", 'host-operation-activation'),
    ("TK85 a save that ended early hides the list until the next request on that page", 'OA29', S + "PhoneLink/PhoneOperationActivation.swift",
     "            try withStore(preparing: false) { files, _ in try Store.finish(files) }\n", "", 'host-operation-activation'),
    ("TK86 a lost page counts as an unused one, and its requests are carried out again", 'OA33', S + "PhoneLink/PhoneOperationStore.swift",
     "guard heads[number].isEmpty || heads[number] == Store.allocated else", "guard Store.capacity > 0 else", 'host-operation-activation'),
    ("TK87 the list is given out although a page of the record is lost", 'OA33', S + "PhoneLink/PhoneOperationInstallation.swift",
     "guard head == Store.allocated else", "guard !head.isEmpty else", 'host-operation-activation'),
    ("TK88 a running assistant keeps its name beside a lock file that others may read, as the installer makes it", 'OR17',
     "TelegramConcierge/CLI/LiveRename+Evidence.swift", "let placementID = try UpgradeFiles.heldInstallation() else",
     "let placementID = try Owners.held(UpgradeService.installDir.appendingPathComponent(InstallPlacementLock.fileName)) else", 'host-own-runner'),
    ("TK89 one of Briglia's folders may not be a link", 'OA34', S + "PhoneLink/PhoneMembership.swift",
     "guard stat(root.path, &info) == 0 else { throw Unknown() }", "guard lstat(root.path, &info) == 0 else { throw Unknown() }", 'host-operation-activation'),
    ("TK90 the record of the phones' requests is not opened through a link", 'OA34', S + "Host/HostContext.swift",
     "let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)", "let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)", 'host-operation-activation'),
    ("TK91 there are no AI choices when Briglia's folders are links", 'OA34', S + "PhoneLink/PhonePickerAuthority.swift",
     "guard stat(url.path, &value) == 0, value.st_uid == geteuid(),", "guard lstat(url.path, &value) == 0, value.st_uid == geteuid(),", 'host-operation-activation'),
    ("TK92 a folder inside Briglia's may be a link", 'OA35', S + "PhoneLink/PhoneMembership.swift",
     "guard lstat(folder.path, &info) == 0 else { throw Unknown() }", "guard stat(folder.path, &info) == 0 else { throw Unknown() }", 'host-operation-activation'),
    ("TK93 a link on the way inside Briglia's folders is not noticed", 'OA35', "TelegramConcierge/CLI/PhoneEnrollmentOwners.swift",
     "(root.resolvingSymlinksInPath().path + String(folder.path.dropFirst(root.path.count))).utf8)", "folder.resolvingSymlinksInPath().path.utf8)", 'host-operation-activation'),
    ("TK94 a folder that others may open is accepted at the end of a link", 'OA35', S + "PhoneLink/PhoneMembership.swift",
     "info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else { throw Unknown() }\n        return HostDir.FileIdentity(info)",
     "info.st_mode & S_IFMT == S_IFDIR else { throw Unknown() }\n        return HostDir.FileIdentity(info)", 'host-operation-activation'),
    ("TK95 a link that leads to another folder in the middle of a change is not noticed", 'OA37', S + "Host/HostContext.swift",
     "&& FileIdentity(named) == FileIdentity(held)\n                && (!data", "\n                && (!data", 'host-operation-activation'),
    ("TK96 a link to a disk that is not connected counts as a folder that is gone", 'OA38', S + "Host/HostContext.swift",
     "        if errno == ENOENT, lstat(path, &info) == 0 { errno = ENOTDIR }\n", "", 'host-operation-activation'),
    ("TK97 the others don't run when what they share is a link", 'OR50', "TelegramConcierge/CLI/SoloPublication.swift",
     "[MachinePaths.sharedRoot(), MachinePaths.defaultDataRoot()].contains", "[MachinePaths.defaultDataRoot()].contains", 'host-own-runner-links'),
    ("TK98 nobody can delete an assistant when the folder of all of them is a link", 'OR51', "TelegramConcierge/CLI/AssistantFolders.swift",
     "present(url.deletingLastPathComponent(), linked: true)", "present(url.deletingLastPathComponent(), linked: false)", 'host-own-runner-links'),
    ("TK99 a choice is refused when the list of assistants changes for the others", 'AM17', S + "PhoneLink/PhoneExtraPicker.swift",
     "            return roster(in: try AssistantRegistry.read(paths), profile: profile)\n",
     "            return try PhonePrivateFile.info(paths.registry).map { PhonePublicIdentity.fileStamp($0) }\n", 'phone-access-moments'),
    ("TK100 a list of phones that is being written ends an AI choice for good", 'DA9b', SERVICE,
     "look: { try lifetime.look() && transport.look() && lifetime.look() }))", "look: { lifetime.isValid && transport.isValid && lifetime.isValid }))", 'host-delegated-access'),
    ("TK101 a list that is only in use is a no to an AI choice that is being noted", 'DA9b', SERVICE,
     "var isDenied: Bool { (try? look()) == false }", "var isDenied: Bool { (try? look()) != true }", 'host-delegated-access'),
    ("TK102 an AI choice is refused at once when a file is in use while it is prepared", 'AM18', S + "Settings/SettingsWriter+PhonePicker.swift",
     "while busy(result), DispatchTime.now() < deadline,", "while busy(result), DispatchTime.now() >= deadline,", 'phone-access-moments'),
    ("TK110 a second that passes while a phone is being connected ends that for good", 'EF13', SERVICE,
     "Unknown(busy: overtaken || AssistantChanges.passing(error))", "Unknown(busy: AssistantChanges.passing(error))", 'host-enrollment-failures'),
    ("TK111 a phone's message that is saved while another phone is being connected ends that for good", 'EF13b',
     "TelegramConcierge/CLI/PhoneEnrollmentSocket.swift",
     "            if !passing, let looked { passing = await looked.service.hasMoved(since: looked.extra) }\n", "", 'host-enrollment-failures'),
    ("TK119 the same once both sides had agreed on the grant", 'EF13c', SERVICE,
     "        guard !hasMoved(since: extra) else { throw PhonePrivateFile.Unknown(busy: true) }\n", "", 'host-enrollment-failures'),
    ("TK120 the same when the grant was made but not handed over", 'EF13d', S + "PhoneLink/PhoneEnrollmentAuthority.swift",
     "guard try fingerprint(for: key) == proof else { throw PhonePrivateFile.Unknown(busy: true) }",
     "guard try fingerprint(for: key) == proof else { throw PhonePrivateFile.Unknown() }", 'host-enrollment-failures'),
    ("TK112 an assistant that takes no phones now is asked again and again", 'EF14', SERVICE,
     "let overtaken = !installed && started", "let overtaken = started", 'host-enrollment-failures'),
    ("TK113 an assistant that stopped counts as one that is only in use", 'EF14a', SERVICE,
     "let overtaken = !installed && started && mine == epoch && transition.isRevoked", "let overtaken = !installed && transition.isRevoked", 'host-enrollment-failures'),
    ("TK114 an AI choice that meets a file in use while it is noted ends there", 'PW41', S + "Settings/SettingsWriter+PhonePicker.swift",
     "(error as? PhonePrivateFile.Unknown)?.busy == true, wanted() else { throw error }\n",
     "(error as? PhonePrivateFile.Unknown)?.busy == true, !wanted() else { throw error }\n", 'host-picker-writer'),
    ("TK115 an AI choice that was noted by a try that was cut off counts as one that came before", 'PW41', S + "Settings/PhonePickerReservation.swift",
     "return (write.noted ? .first : .retry, nil)", "return (.retry, nil)", 'host-picker-writer'),
    ("TK116 a file in use ends an AI choice because its request can't be looked up", 'AM19', S + "PhoneLink/PhonePickerOwner.swift",
     "            return access.phoneContext?.validity.isDenied ?? true\n", "            return true\n", 'phone-access-moments'),
    ("TK117 the phone is not told how a change ended when the list of assistants stays in use for longer", 'AM20', SERVICE,
     "            let last = now >= start + Self.lookSeconds || ", "            let last = late || now >= start + Self.lookSeconds || ", 'phone-access-moments'),
    ("TK118 a file in use counts as a phone that is gone when a change is over", 'AM21', SERVICE,
     "                do { allowed = try request.context.validity.look() } catch {\n                    if !last { return nil }\n                }\n",
     "                allowed = request.context.validity.isValid\n", 'phone-access-moments'),
    ("TK125 the phone is looked up once more to be told that it can try again", 'OR57', SERVICE,
     "        guard let manager = carriers as? ConversationManager else { return nil }\n        let pick = ",
     "        guard let manager = carriers as? ConversationManager, let link = machine,\n              link.devices.contains(where: { $0.key == transport.context.device }) else { return nil }\n        let pick = ", 'host-own-runner'),
    ("TK126 an older update's record keeps the list of assistants from the iPhone", 'HD10-by-hand', S + "PhoneLink/PhoneOperationActivation.swift",
     "if UpgradeBarrier.isOutdated(saved, paths) { return data }", "_ = UpgradeBarrier.isOutdated(saved, paths)", 'host-discovery'),
    ("TK128 an installation record that is exchanged during the call is not noticed", 'HD8-exchanged', S + "PhoneLink/PhoneOperationActivation.swift",
     "                if let installed, let pin {\n                    guard try Self.installation(validate: false) == installed,\n",
     "                if let installed, let pin {\n                    guard try Self.installation(validate: false).isEmpty == installed.isEmpty,\n", 'host-discovery'),
    ("TK129 the list is given out although the record names another program", 'HD8-same', S + "PhoneLink/PhoneOperationActivation.swift",
     "                      UpgradeBarrier.validatedInstalled(paths) == saved else { throw Denied() }\n",
     "                      saved.sequence > 0 else { throw Denied() }\n", 'host-discovery'),
    ("TK60 a save of an assistant's own settings during a look ends its phone's question for good", 'AM12', S + "PhoneLink/PhoneMembership.swift",
     "guard try stamp() == before else { throw PhonePrivateFile.Unknown(busy: true) }", "guard try stamp() == before else { throw PhonePrivateFile.Unknown() }", 'phone-access-moments'),
    ("TK61 a file that is saved while it is read counts as unreadable", 'AM13', S + "PhoneLink/PhoneMembership.swift",
     "        throw Unknown(busy: now.map { PhonePublicIdentity.fileStamp($0) } != PhonePublicIdentity.fileStamp(value))\n",
     "        _ = now\n        throw Unknown()\n", 'phone-access-moments'),
    ("TK64 a save of the phone link that meets another decision in this process ends the link", 'AM14', S + "PhoneLink/PhoneLinkStore.swift",
     "guard UpgradeAuthority.publication.lock(before: deadline) else {", "guard UpgradeAuthority.publication.try() else {", 'phone-access-moments'),
    ("TK65 a save of the phone link that meets a reader of the list of phones ends the link", 'AM14', S + "PhoneLink/PhoneMembership.swift",
     "where unknown.busy && Date() < deadline { usleep(1_000) }", "where unknown.busy && deadline < Date() { usleep(1_000) }", 'phone-access-moments'),
    ("TK66 a waiting AI choice that was made for something else keeps every later one out", 'PW39', S + "Settings/SettingsWriter.swift",
     "catch is PhonePickerOwner.Outdated { return Self.drop(stage, intent, .stale) }", "catch is PhonePickerOwner.Outdated { return nil }", 'host-picker-writer'),
    ("TK67 the first other assistant ends a waiting AI choice of the first one", 'OR38', S + "PhoneLink/PhonePickerAuthority.swift",
     "                          saved.exits[\"\\(device.key.hex).\\(device.pairingGeneration)\"] == nil else { throw Denied() }\n",
     "                          saved.exits[\"\\(device.key.hex).\\(device.pairingGeneration)\"] == nil else { throw Denied() }\n                    fields.append(saved.identity)\n", 'host-own-runner'),
    ("TK62 a question that ended before its time is up leaves no hint", 'OR37', SERVICE,
     "        if obstacle != Self.phoneGone { choiceWatch.missed(by: phone, tick: ticks) }\n",
     "        if DispatchTime.now() >= deadline { choiceWatch.missed(by: phone, tick: ticks) }\n", 'host-own-runner'),
    ("TK59 a start forgets that a cut off AI choice had changed nothing", 'PW37', S + "Settings/SettingsCallerRequests.swift",
     "let stopped = doc.stoppedEarly(records[index])", "let stopped = false", 'host-picker-writer'),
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
    refuse_live_name(binary)
    env = {k: v for k, v in os.environ.items() if not k.startswith("BRIGLIA_")}
    # (Stage S10) The network guard, on for every run (the selftest also
    # turns it on itself).
    env["BRIGLIA_BLOB_GUARD"] = "1"
    env["XDG_CONFIG_HOME"] = str(Path(workdir) / "outer-config")
    env["XDG_DATA_HOME"] = str(Path(workdir) / "outer-data")
    extra = ["--stop-after", stop_after] if stop_after else []
    return run([str(binary), COMMAND, "--only", group] + extra, workdir, timeout=900, env=env)


# On macOS the default profile's preferences follow the EXECUTABLE NAME, not
# the XDG roots: a binary named `briglia` would read and write the live
# assistant's domain. Every selftest therefore runs through a hard link (copy
# as fallback) with a private name, refreshed after each build, and the domain
# is deleted at the end (as phone_polish_break_test.py; Codex Part A round 2,
# note d).
PRIVATE_NAME = f"briglia-channel-breaks-{os.getpid()}"


def private_binary(binary, workdir):
    """The freshly built binary under the private name, inside the scratch directory."""
    linked = Path(workdir) / PRIVATE_NAME
    if linked.exists() or linked.is_symlink():
        linked.unlink()
    try:
        os.link(binary, linked)
    except OSError:
        shutil.copy2(binary, linked)
    return linked


def forget_private_domain():
    if sys.platform == "darwin":
        subprocess.run(["defaults", "delete", PRIVATE_NAME], capture_output=True)
        plist = Path.home() / "Library" / "Preferences" / f"{PRIVATE_NAME}.plist"
        if plist.exists():
            plist.unlink()


def refuse_live_name(binary):
    name = Path(binary).name
    if name != PRIVATE_NAME or name == "briglia":
        raise RuntimeError(f"refusing to launch {name!r}: selftests run only under the private name {PRIVATE_NAME}")


def isolation_selftest(selftest_call):
    """Offline: the runner never launches a binary named `briglia` (stubbed launcher)."""
    global run
    seen = []
    real = run
    run = lambda cmd, cwd, timeout=None, env=None: seen.append(cmd) or subprocess.CompletedProcess(cmd, 0, "", "")
    work = Path(tempfile.mkdtemp(prefix="briglia-iso-"))
    try:
        fake = work / "briglia"
        fake.write_text("#!/bin/sh\nexit 0\n")
        refused = False
        try:
            selftest_call(fake, work)
        except RuntimeError:
            refused = True
        linked = private_binary(fake, work)
        selftest_call(linked, work)
        ok = refused and len(seen) == 1 and Path(seen[0][0]).name == PRIVATE_NAME
        print(("✔" if ok else "✖") + " ISO2 the runner refuses a binary named briglia and launches only the private name"
              + ("" if ok else f" (refused {refused}, launched {seen})"))
        return 0 if ok else 1
    finally:
        run = real
        shutil.rmtree(work, ignore_errors=True)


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
    ap.add_argument("--matcher-selftest", action="store_true")
    ap.add_argument("--isolation-selftest", action="store_true")
    args = ap.parse_args()
    if args.isolation_selftest:
        return isolation_selftest(lambda binary, work: selftest(binary, work, "host-relays"))
    if args.matcher_selftest:
        return break_matcher.run_matcher_selftest()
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
    kinds = {}
    preconditions = break_matcher.precondition_lines(ROOT, ["TelegramConcierge/CLI/PhoneChannelSelftest*.swift"])
    try:
        binary = private_binary(build(tree, scratch), work)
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
                binary = private_binary(build(tree, scratch), work)
                verdict = None
                out = ""
                for attempt in (1, 2):
                    try:
                        r = selftest(binary, work, group, stop_after=check)
                    except subprocess.TimeoutExpired:
                        verdict = "hung"
                        break
                    out = r.stdout + r.stderr
                    verdict = break_matcher.judge(out, r.returncode, check, preconditions)
                    if verdict != "inconclusive":
                        break
                    print(f"  … {label}: inconclusive (a setup guard failed), attempt {attempt}", flush=True)
                executed += 1
                if verdict == "hung":
                    print(f"✖ {label}: the selftest hung (timeout)", flush=True)
                    failures += 1
                    continue
                kinds[verdict] = kinds.get(verdict, 0) + 1
                if verdict in ("assertion", "precondition"):
                    print(f"✔ caught: {label}  [{check}]" + ("  (on a precondition line)" if verdict == "precondition" else ""), flush=True)
                else:
                    failures += 1
                    why = "INCONCLUSIVE twice: a setup guard failed" if verdict == "inconclusive" else "NOT caught"
                    print(f"✖ {why}: {label}  [{check}] (exit {r.returncode})", flush=True)
                    if args.verbose:
                        print(out[-2500:])
            except RuntimeError as e:
                failures += 1
                executed += 1
                print(f"✖ {label}: {str(e)[:1500]}", flush=True)
            finally:
                (tree / rel).write_text(original, encoding="utf-8")
        break_matcher.report(executed, failures, kinds)
        return 1 if failures else 0
    finally:
        forget_private_domain()
        if not args.keep_build:
            shutil.rmtree(work, ignore_errors=True)
        else:
            shutil.rmtree(tree, ignore_errors=True)


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
