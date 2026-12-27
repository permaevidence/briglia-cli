#!/usr/bin/env python3
"""P0/P1 source guard for persisted models, including absent optional fields.

Deliberately conservative: changes to these declarations (even comments or an
extraction) require independent review of the contract manifest. Raw persisted
fixtures separately cover writer behavior; this is not a universal Swift parser.
"""
import hashlib
import json
from pathlib import Path
import subprocess
import cm_split_paths as cmp

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = ROOT / 'scripts/fixtures/chat-lifecycle/persistence-contract.json'
SNAPSHOT_MANIFEST = ROOT / 'scripts/fixtures/chat-lifecycle/prune-persistence-contract.json'
ACTIVE_MANIFEST = ROOT / 'scripts/fixtures/chat-lifecycle/active-compaction-persistence-contract.json'
IMAGE_MANIFEST = ROOT / 'scripts/fixtures/chat-lifecycle/image-schema-persistence-contract.json'
P2_MANIFEST = ROOT / 'scripts/fixtures/chat-lifecycle/responses-persistence-contract.json'
CHRONOLOGY_MANIFEST = ROOT / 'scripts/fixtures/chat-lifecycle/chronology-persistence-contract.json'
WEB_SUBAGENT_MANIFEST = ROOT / 'scripts/fixtures/chat-lifecycle/web-subagent-persistence-contract.json'
ORPROVIDER_MANIFEST = ROOT / 'scripts/fixtures/chat-lifecycle/orprovider-persistence-contract.json'
GPT_PATCH_MANIFEST = ROOT / 'scripts/fixtures/chat-lifecycle/gpt-patch-persistence-contract.json'
ROOM_MANIFEST = ROOT / 'scripts/fixtures/chat-lifecycle/room-persistence-contract.json'
WATCHERS_MANIFEST = ROOT / 'scripts/fixtures/chat-lifecycle/watchers-persistence-contract.json'
SUBMIT_MANIFEST = ROOT / 'scripts/fixtures/chat-lifecycle/submit-persistence-contract.json'
_MESSAGE_ROOM = '66d7d1cde9357a492b89e3137221a6918fdb30e480ebb9580eebd37282d18e5f'
ROOM_FILES = ['TelegramConcierge/Services/RoomDelivery.swift', 'TelegramConcierge/Services/AssistantRoom.swift']
_TOOL_MODELS_WATCHERS = '5c41fb60f49af96dd5608b749fcb78351de783541d509db1fcde93e630d310de'
_TOOL_MODELS_ROOM = '84dbf7a68029b3da7cce2388f410e95a727abf337c67c1a797fb676129040d6b'
_TOOL_MODELS_ROOM_BEFORE_DISCOVERY = '657317ae4c5ac771c2328585e4a82b975ea12034e22d8f5628e2827417252e71'
_TOOL_MODELS_0284 = '270183317f9b37326d91d1260e43bb4ceb6b3423aa013d59c30b30cd3f4167d4'
_TOOL_MODELS_DISCOVERY = '4ef41485a0cd50c1e05f0ae60a5cf08114812b99a2da04f5d3663e9f9221fd2e'
FILES = ['TelegramConcierge/Models/Message.swift', 'TelegramConcierge/Models/ToolModels.swift',
         'TelegramConcierge/Services/HarnessAnnotations.swift']
REGIONS = {
    cmp.MAIN:
        ('    private struct ContextUsageSnapshot: Codable {', '    private struct ToolAwareResponse {'),
    'TelegramConcierge/Services/SubagentSessionRegistry.swift':
        ('    struct Session: Codable {', '    private var sessions: [String: Session] = [:]'),
    'TelegramConcierge/Services/OpenRouterService.swift':
        ('struct ToolInteraction: Codable {', '// MARK: - Request Models'),
}

def digest(read):
    result = {}
    for path in FILES:
        result[path] = hashlib.sha256(read(path)).hexdigest()
    for path, (start, end) in REGIONS.items():
        if path == cmp.MAIN:
            result[path + '#declaration'] = hashlib.sha256(cm_segment(read).encode()).hexdigest()
            continue
        text = read(path).decode()
        if text.count(start) != 1 or text.count(end) != 1:
            raise RuntimeError('Persisted declaration anchor changed: ' + path)
        segment = text[text.index(start):text.index(end)]
        if not segment: raise RuntimeError('Reordered persisted declaration: ' + path)
        result[path + '#declaration'] = hashlib.sha256(segment.encode()).hexdigest()
    return result


def _present(read, path):
    try:
        read(path)
        return True
    except (FileNotFoundError, KeyError):
        return False


def cm_segment(read):
    """The ContextUsageSnapshot..ToolAwareResponse region of the main ConversationManager file.

    0.2.59 split (plan v3 §6.1, D5): both declarations stay in the main file and
    may be promoted (`private ` deleted). Each anchor is accepted in its base or
    promoted spelling, independently; duplicate variants of one anchor, a second
    occurrence, reversed anchors or the region outside the main file fail. When
    the start anchor is promoted, `    private ` is restored at the segment's first
    line before hashing. No other byte is normalised."""
    start_variants = ('    private struct ContextUsageSnapshot: Codable {', '    struct ContextUsageSnapshot: Codable {')
    end_variants = ('    private struct ToolAwareResponse {', '    struct ToolAwareResponse {')
    others = [p for p in cmp.ALL_SPLIT_PATHS if _present(read, p)]
    for p in others:
        text = read(p).decode()
        for v in start_variants + end_variants:
            if _count(text, v):
                raise RuntimeError('Persisted declaration anchor outside the main ConversationManager file: ' + p)
    text = read(cmp.MAIN).decode()
    found = []
    for variants, label in ((start_variants, 'start'), (end_variants, 'end')):
        hits = [(v, i) for v in variants for i in _positions(text, v)]
        if len(hits) != 1:
            raise RuntimeError(f'Persisted declaration anchor changed ({label}: {len(hits)} occurrences across both spellings): ' + cmp.MAIN)
        found.append(hits[0])
    (sv, si), (ev, ei) = found
    if ei <= si:
        raise RuntimeError('Reordered persisted declaration: ' + cmp.MAIN)
    segment = text[si:ei]
    if sv == start_variants[1]:
        segment = start_variants[0] + segment[len(sv):]
    return segment


def _positions(text, needle):
    """Every occurrence (anywhere, as before the split); each must also start a line."""
    out, i = [], text.find(needle)
    while i >= 0:
        if i and text[i - 1] != '\n':
            raise RuntimeError('Persisted declaration anchor not at a line start: ' + needle.strip())
        out.append(i)
        i = text.find(needle, i + 1)
    return out


def _count(text, needle):
    return text.count(needle)


def _reverse_discovery(tool_models):
    from grep_description_migration import AFTER, BEFORE
    if tool_models.count(AFTER) != 1 or BEFORE in tool_models:
        raise RuntimeError('Invalid grep description migration in ' + FILES[1])
    return hashlib.sha256(tool_models.replace(AFTER, BEFORE, 1)).hexdigest()


def _watchers_reference(root, current, tool_models, source):
    # 0.2.87 changed only ToolModels.swift: the manage_reminders tool, the
    # texts of the bash tools and one log line. No persisted type changed.
    # Pin the raw candidate first, then undo the reviewed hunks and require
    # the exact room file; everything else goes through the room contract.
    failure = 'Persisted model contract changed (nil fields count): watchers'
    try:
        watchers = json.loads(WATCHERS_MANIFEST.read_text())
    except (OSError, ValueError) as error:
        raise RuntimeError(failure) from error
    if (not isinstance(watchers, dict) or watchers.get('source') != source
            or watchers.get('sha256') != {FILES[1]: current[FILES[1]]}):
        raise RuntimeError(failure)
    from manage_reminders_migration import reverse_swift
    from bash_waits_migration import reverse_swift as reverse_waits
    from log_text_migration import reverse_swift as reverse_log
    original = reverse_swift(reverse_waits(reverse_log(tool_models)))
    if hashlib.sha256(original).hexdigest() != _TOOL_MODELS_ROOM:
        raise RuntimeError('The 0.2.87 tool migrations did not restore the room ' + FILES[1])
    return _room_reference(root, {**current, FILES[1]: _TOOL_MODELS_ROOM}, original, source)


def _room_reference(root, current, tool_models, source):
    # Require the complete raw candidate before reversing even the grep sentence.
    # Keep the new files out of digest() so historical trees need neither file.
    failure = 'Persisted model contract changed (nil fields count): room'
    try:
        room = json.loads(ROOM_MANIFEST.read_text())
        extra = {path: hashlib.sha256((root / path).read_bytes()).hexdigest() for path in ROOM_FILES}
    except (OSError, ValueError) as error:
        raise RuntimeError(failure) from error
    if (not isinstance(room, dict) or room.get('source') != source
            or room.get('sha256') != {**current, **extra}):
        raise RuntimeError(failure)
    if _reverse_discovery(tool_models) != _TOOL_MODELS_ROOM_BEFORE_DISCOVERY:
        raise RuntimeError('Grep description migration did not restore pre-discovery room ' + FILES[1])

    # The three declarations were unchanged. Carry their actual digests into
    # the independent GPT patch comparison and pin all three pre-room files.
    return {
        **current,
        FILES[0]: 'ede6d4122232db43ffa9b6aa31d58c81d9a4b65daf39916f6d524a2d4657bbfc',
        FILES[1]: _TOOL_MODELS_0284,
        FILES[2]: 'eb5b8169c68bd4fea5d9a4c4e99da47178a059a0fd8b9ba1640222f0c98a51e3',
    }


def verify(root=ROOT):
    from chat_wire_baseline import SOURCE
    frozen = json.loads(MANIFEST.read_text())
    if frozen['source'] != SOURCE:
        raise RuntimeError('Persistence contract SOURCE changed: independent rebaseline required')
    baseline = frozen['sha256']
    # Hash and, for the reviewed discovery change only, reverse the same bytes.
    tool_models = (root / FILES[1]).read_bytes()
    current = digest(lambda path: tool_models if path == FILES[1] else (root / path).read_bytes())
    # P0 remains immutable. P2's additive optional fields have a separate exact
    # candidate manifest, reviewed with the P2 implementation, never a rewritten
    # baseline. Raw no-Responses fixture bytes must still match the old binary.
    # The optional submit origin is independent of the tool descriptions.
    # Require the exact new Message file, then check every prior pin.
    if current[FILES[1]] in (_TOOL_MODELS_WATCHERS, _TOOL_MODELS_ROOM) and current[FILES[0]] != _MESSAGE_ROOM:
        failure = 'Persisted model contract changed (nil fields count): submit'
        try:
            submit = json.loads(SUBMIT_MANIFEST.read_text())
        except (OSError, ValueError) as error:
            raise RuntimeError(failure) from error
        if (not isinstance(submit, dict) or submit.get('source') != SOURCE
                or submit.get('sha256') != {FILES[0]: current[FILES[0]]}):
            raise RuntimeError(failure)
        current = {**current, FILES[0]: _MESSAGE_ROOM}
    if current[FILES[1]] == _TOOL_MODELS_WATCHERS:
        comparison = _watchers_reference(root, current, tool_models, SOURCE)
        manifests = (GPT_PATCH_MANIFEST,)
    elif current[FILES[1]] == _TOOL_MODELS_ROOM:
        comparison = _room_reference(root, current, tool_models, SOURCE)
        manifests = (GPT_PATCH_MANIFEST,)
    elif current[FILES[1]] == _TOOL_MODELS_DISCOVERY:
        original = _reverse_discovery(tool_models)
        if original != _TOOL_MODELS_0284:
            raise RuntimeError('Grep description migration did not restore v0.2.84 ' + FILES[1])
        comparison = {**current, FILES[1]: original}
        manifests = (GPT_PATCH_MANIFEST,)
    else:
        if current == baseline:
            return
        comparison = current
        manifests = (P2_MANIFEST, SNAPSHOT_MANIFEST, ACTIVE_MANIFEST, IMAGE_MANIFEST,
                     CHRONOLOGY_MANIFEST, WEB_SUBAGENT_MANIFEST, ORPROVIDER_MANIFEST, GPT_PATCH_MANIFEST)
    for manifest in manifests:
        if manifest.exists():
            additive = json.loads(manifest.read_text())
            if additive.get('source') == SOURCE and comparison == additive.get('sha256'):
                return
    changed = [k for k in current if current[k] != baseline.get(k)]
    raise RuntimeError('Persisted model contract changed (nil fields count): ' + ', '.join(changed))

if __name__ == '__main__':
    verify()
    print('Persisted model source contract PASS')
