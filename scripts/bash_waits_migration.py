"""Change the wait texts of bash and bash_manage after the manage_reminders migration; undo it first on lifecycle candidates.

0.2.87: a background command can be waited for again and again, up to 240
seconds each. Only these pinned sentences move, each exactly once.
"""
import base64
import copy
import json
from pathlib import Path

from manage_reminders_migration import LIFECYCLE, WIRE

RULE = json.loads((Path(__file__).parent / 'fixtures/chat-wire/bash-waits-r1.json').read_text())
TEXTS = [(h['tool'], h['before'], h['after']) for h in RULE['main']]
# The Swift source of the same change, for the persistence contract.
SWIFT = [(h['before'].encode(), h['after'].encode()) for h in RULE['main'] + RULE['subagent']]


def _edit(item, field, name, variant, forward):
    body = base64.b64decode(item[field], validate=True)
    tools = [t for t in json.loads(body).get('tools') or [] if t.get('function', {}).get('name') in ('bash', 'bash_manage')]
    found = {t['function']['name']: json.dumps(t, ensure_ascii=False) for t in tools}
    if variant == 'none':
        if tools:
            raise RuntimeError(f'{name}: unexpected bash tools')
        return
    if len(tools) != 2 or len(found) != 2:
        raise RuntimeError(f'{name}: expected one bash and one bash_manage tool')
    for tool, before, after in TEXTS:
        old, new = (before, after) if forward else (after, before)
        if found[tool].count(old) != 1 or body.count(old.encode()) != 1 or new.encode() in body:
            raise RuntimeError(f'{name}: missing, misplaced or repeated wait text in {tool}')
        body = body.replace(old.encode(), new.encode(), 1)
    item[field] = base64.b64encode(body).decode()


def migrate_wire_fixtures(fixtures):
    if fixtures.keys() != WIRE.keys():
        raise RuntimeError('bash waits wire inventory changed')
    result = copy.deepcopy(fixtures)
    for name, item in result.items():
        _edit(item, 'body_base64', name, WIRE[name], True)
    return result


def reverse_candidate(actual):
    names = [c['fixture'] for c in actual['captures']]
    if len(names) != len(set(names)) or set(names) != LIFECYCLE.keys():
        raise RuntimeError('bash waits lifecycle inventory changed')
    result = copy.deepcopy(actual)
    for c in result['captures']:
        _edit(c, 'body', c['fixture'], LIFECYCLE[c['fixture']], False)
    return result


def reverse_swift(source):
    """ToolModels.swift as it was before this change. Each reviewed text must be there exactly once."""
    for before, after in SWIFT:
        if source.count(after) != 1 or before in source:
            raise RuntimeError('Invalid bash waits migration in ToolModels.swift')
        source = source.replace(after, before, 1)
    return source
