"""Change one grep sentence after the wire migrations and undo it first on lifecycle candidates."""
import base64
import copy
import hashlib
import json
from pathlib import Path


RULE = json.loads((Path(__file__).parent / 'fixtures/chat-wire/grep-description-r1.json').read_text())
BEFORE, AFTER = RULE['before'].encode(), RULE['after'].encode()


def inventory(entries):
    result = {}
    for name, variant in entries:
        if name in result:
            raise RuntimeError(f'{name}: duplicate grep inventory entry')
        result[name] = variant
    return result


WIRE = inventory((f'{model}-{i}', variant) for model in RULE['wire_models']
                 for variant, indices in RULE['wire_indices'].items() for i in indices)
LIFECYCLE = inventory((name, variant) for variant, names in RULE['lifecycle_captures'].items()
                      for name in names)


def _edit(item, field, name, variant, old, new):
    body = base64.b64decode(item[field], validate=True)
    tools = json.loads(body).get('tools') or []
    grep = [t for t in tools if t.get('function', {}).get('name') == 'grep']
    if variant == 'no_grep':
        if grep or BEFORE in body or AFTER in body:
            raise RuntimeError(f'{name}: unexpected grep tool or fallback text')
        return
    if len(grep) != 1 or grep[0].get('type') != 'function':
        raise RuntimeError(f'{name}: expected exactly one grep function')
    description = grep[0]['function'].get('description', '')
    # Require the entire reviewed description (including the correct Agent hint)
    # and its unique Foundation encoding. Never reserialize a request.
    encoded = json.dumps(description, ensure_ascii=False).replace('/', '\\/').encode()
    if body.count(old) != 1 or new in body or old not in encoded or body.count(encoded) != 1:
        raise RuntimeError(f'{name}: missing, misplaced or repeated grep fallback text')
    original = description.encode().replace(AFTER, BEFORE, 1)
    if hashlib.sha256(original).hexdigest() != RULE['original_description_sha256'][variant]:
        raise RuntimeError(f'{name}: unreviewed grep description')
    item[field] = base64.b64encode(body.replace(old, new, 1)).decode()


def migrate_wire_fixtures(fixtures):
    if fixtures.keys() != WIRE.keys():
        raise RuntimeError('grep wire inventory changed')
    result = copy.deepcopy(fixtures)
    for name, item in result.items():
        _edit(item, 'body_base64', name, WIRE[name], BEFORE, AFTER)
    return result


def reverse_candidate(actual):
    names = [c['fixture'] for c in actual['captures']]
    if len(names) != len(set(names)) or set(names) != LIFECYCLE.keys():
        raise RuntimeError('grep lifecycle inventory changed')
    result = copy.deepcopy(actual)
    for capture in result['captures']:
        name = capture['fixture']
        _edit(capture, 'body', name, LIFECYCLE[name], AFTER, BEFORE)
    return result
