"""Wire r13 / lifecycle toolchain-hint step: tell the agent where its tools are (0.2.76, follow-up 11).

One exact insertion, with its own fail-closed inventory
(fixtures/chat-wire/toolchain-hint-r1.json): the main agent's system prompt
(the .main lane) gains one bullet in its tool-use guidance, right after the
remote-repos bullet, naming Briglia's launchers, the Python environment once
it is ready, the computer's own Python and `briglia-toolchain status`. The
bullet is present only where tool packs exist (macOS on Apple silicon, Linux
x86-64 and arm64), which covers every platform the frozen captures were made
on. Subagents share the prompt builder but not the bullet: their captures
keep the remote-repos bullet followed by the blank line.

Never rewrites a frozen reference or normalizes prompt text. Wire inserts the
bullet forward on the reviewed captures (after r12); lifecycle removes it from
the CANDIDATE before the existing drop-gws-wa → r14 → r3 chain. Every listed
capture must hold the anchor exactly once (with the blank line after it) and
no bullet (wire) or exactly the bullet (lifecycle candidate); an unlisted
wire capture holds neither the anchor nor the bullet, and an unlisted
lifecycle capture holds the anchor only as it was (followed by the blank
line) and never the bullet.
"""
import base64
import copy
import json
from pathlib import Path

RULE = json.loads((Path(__file__).parent / 'fixtures/chat-wire/toolchain-hint-r1.json').read_text())


def escaped(text):
    # Foundation encodes literal slash as \/; edits are byte replaces inside the JSON string.
    return json.dumps(text, ensure_ascii=False).replace('/', '\\/')[1:-1].encode()


ANCHOR = escaped(RULE['anchor'])          # the end of the remote-repos bullet, with its newline
BULLET = escaped(RULE['bullet'])          # the new bullet line, with its newline
FOLLOW = escaped(RULE['follow'])          # what follows the anchor today: the blank line
MARKER = escaped("Briglia's own tools come first")   # once in the bullet, nowhere else


def forward(body):
    if body.count(ANCHOR + FOLLOW) != 1 or body.count(ANCHOR) != 1 or MARKER in body:
        raise RuntimeError('Expected the remote-repos bullet exactly once, followed by the blank line, and no toolchain bullet')
    return body.replace(ANCHOR + FOLLOW, ANCHOR + BULLET + FOLLOW, 1)


def reverse(body):
    if body.count(ANCHOR + BULLET + FOLLOW) != 1 or body.count(ANCHOR) != 1 or body.count(MARKER) != 1:
        raise RuntimeError('Expected the toolchain bullet exactly once, right after the remote-repos bullet')
    return body.replace(ANCHOR + BULLET + FOLLOW, ANCHOR + FOLLOW, 1)


def migrate_wire_fixtures(fixtures):
    names = set(RULE['wire_fixtures'])
    if not names.issubset(fixtures):
        raise RuntimeError('toolchain-hint wire inventory changed')
    result = copy.deepcopy(fixtures)
    for name, item in result.items():
        body = base64.b64decode(item['body_base64'], validate=True)
        if name in names:
            body = forward(body)
        elif ANCHOR in body or MARKER in body:
            raise RuntimeError(f'{name}: tool-use guidance on an unreviewed wire capture')
        item['body_base64'] = base64.b64encode(body).decode()
    return result


def reverse_candidate(actual):
    result = copy.deepcopy(actual)
    captures = [c['fixture'] for c in result['captures']]
    names = set(RULE['lifecycle_captures'])
    if len(captures) != len(set(captures)) or not names.issubset(captures):
        raise RuntimeError('toolchain-hint lifecycle inventory changed')
    for capture in result['captures']:
        body = base64.b64decode(capture['body'], validate=True)
        if capture['fixture'] in names:
            body = reverse(body)
        elif MARKER in body or body.count(ANCHOR) != body.count(ANCHOR + FOLLOW):
            # A subagent capture keeps the remote-repos bullet as it was.
            raise RuntimeError(f"{capture['fixture']}: the toolchain bullet on an unreviewed lifecycle capture")
        capture['body'] = base64.b64encode(body).decode()
    return result
