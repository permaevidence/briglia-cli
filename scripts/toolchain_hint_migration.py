"""Wire r13 / lifecycle toolchain-hint step: tell the agent where its tools are (0.2.76, follow-up 11).

One exact insertion, with its own fail-closed inventory
(fixtures/chat-wire/toolchain-hint-r1.json): the main system prompt's
tool-use guidance gains one bullet, right after the remote-repos bullet,
naming the shell's Python environment and launchers, the computer's own
Python and `briglia-toolchain status`. The bullet is present only where tool
packs exist (macOS on Apple silicon, Linux x86-64 and arm64), which covers
every platform the frozen captures were made on.

Never rewrites a frozen reference or normalizes prompt text. Wire inserts the
bullet forward on the reviewed captures (after r12); lifecycle removes it from
the CANDIDATE before the existing drop-gws-wa → r14 → r3 chain. Every listed
capture must hold the anchor exactly once (with the blank line after it) and
no bullet; every unlisted capture must hold neither the anchor's bullet nor
the new bullet.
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
MARKER = escaped('briglia-toolchain status')


def forward(body):
    if body.count(ANCHOR + FOLLOW) != 1 or body.count(ANCHOR) != 1 or MARKER in body:
        raise RuntimeError('Expected the remote-repos bullet exactly once, followed by the blank line, and no toolchain bullet')
    return body.replace(ANCHOR + FOLLOW, ANCHOR + BULLET + FOLLOW, 1)


def reverse(body):
    if body.count(ANCHOR + BULLET + FOLLOW) != 1 or body.count(MARKER) != 1:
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
        elif ANCHOR in body or MARKER in body:
            raise RuntimeError(f"{capture['fixture']}: tool-use guidance on an unreviewed lifecycle capture")
        capture['body'] = base64.b64encode(body).decode()
    return result
