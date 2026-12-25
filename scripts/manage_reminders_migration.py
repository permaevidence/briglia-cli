"""Replace the manage_reminders tool after the wire migrations and undo it first on lifecycle candidates.

0.2.87 watchers: native modes, docs/inspect/test/update/pause, and shorter
descriptions. The complete tool object is pinned before and after, for each
shell name and for subagents on or off, so no other byte of a request moves.
"""
import base64
import copy
import json
from pathlib import Path

from grep_description_migration import inventory

RULE = json.loads((Path(__file__).parent / 'fixtures/chat-wire/manage-reminders-r1.json').read_text())
TOOLS = {name: (tool['before'].encode(), tool['after'].encode()) for name, tool in RULE['tools'].items()}
NAME = b'"name":"manage_reminders"'
# The Swift source of the same change, for the persistence contract.
SWIFT = [(hunk['before'].encode(), hunk['after'].encode()) for hunk in RULE['swift']]

WIRE = inventory((f'{model}-{i}', variant) for model in RULE['wire_models']
                 for variant, indices in RULE['wire_indices'].items() for i in indices)
LIFECYCLE = inventory((name, variant) for variant, names in RULE['lifecycle_captures'].items() for name in names)


def _edit(item, field, name, variant, forward):
    body = base64.b64decode(item[field], validate=True)
    tools = [t for t in json.loads(body).get('tools') or [] if t.get('function', {}).get('name') == 'manage_reminders']
    if variant == 'none':
        if tools or NAME in body:
            raise RuntimeError(f'{name}: unexpected manage_reminders tool')
        return None
    if len(tools) != 1 or body.count(NAME) != 1:
        raise RuntimeError(f'{name}: expected exactly one manage_reminders tool')
    for shell in RULE['shells']:
        before, after = TOOLS[f'{shell}-{variant}']
        old, new = (before, after) if forward else (after, before)
        if body.count(old) == 1 and new not in body and json.loads(old) == tools[0]:
            item[field] = base64.b64encode(body.replace(old, new, 1)).decode()
            return shell
    raise RuntimeError(f'{name}: unreviewed manage_reminders tool')


def _one_platform(shells):
    if len(shells - {None}) > 1:
        raise RuntimeError('manage_reminders: requests for two platforms in one capture')


def migrate_wire_fixtures(fixtures):
    if fixtures.keys() != WIRE.keys():
        raise RuntimeError('manage_reminders wire inventory changed')
    result = copy.deepcopy(fixtures)
    _one_platform({_edit(item, 'body_base64', name, WIRE[name], True) for name, item in result.items()})
    return result


def reverse_candidate(actual):
    names = [c['fixture'] for c in actual['captures']]
    if len(names) != len(set(names)) or set(names) != LIFECYCLE.keys():
        raise RuntimeError('manage_reminders lifecycle inventory changed')
    result = copy.deepcopy(actual)
    _one_platform({_edit(c, 'body', c['fixture'], LIFECYCLE[c['fixture']], False) for c in result['captures']})
    return result


def reverse_swift(source):
    """ToolModels.swift as it was before this change. Each reviewed hunk must be there exactly once."""
    for before, after in SWIFT:
        if not after or source.count(after) != 1 or (before not in after and before in source):
            raise RuntimeError('Invalid manage_reminders migration in ToolModels.swift')
        source = source.replace(after, before, 1)
    return source
