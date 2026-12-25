"""Byte-level controls for the bash wait texts in both Chat Completions gates."""
import base64
import copy
import json
import unittest
from pathlib import Path

import grep_description_migration_test as grep
import manage_reminders_migration_test as reminders
from bash_waits_migration import RULE, SWIFT, TEXTS, migrate_wire_fixtures, reverse_candidate, reverse_swift
from chat_lifecycle_baseline import compare as compare_lifecycle
from chat_wire_baseline import compare
from manage_reminders_migration import LIFECYCLE, WIRE, migrate_wire_fixtures as migrate_reminders

ROOT = Path(__file__).resolve().parent.parent
MODELS = 'TelegramConcierge/Models/ToolModels.swift'
encode = grep.encode


def wire_fixtures(filename='local-darwin-arm64-r2.json'):
    return migrate_reminders(reminders.wire_fixtures(filename))


def lifecycle_fixtures(filename='local-darwin-arm64-r2.json'):
    return reminders.forward(reminders.lifecycle_fixtures(filename))


def forward(data):
    """What the new version sends, from requests of the previous one."""
    result = copy.deepcopy(data)
    for c in result['captures']:
        body = base64.b64decode(c['body'])
        for _, before, after in TEXTS:
            body = body.replace(before.encode(), after.encode())
        c['body'] = encode(body)
    return result


class BashWaitsMigrationTests(unittest.TestCase):
    def test_the_texts_are_the_swift_source(self):
        new = (ROOT / MODELS).read_bytes()
        old = reverse_swift(new)
        self.assertEqual(len(new) - len(old), sum(len(a) - len(b) for b, a in SWIFT))
        for before, _ in SWIFT:
            self.assertEqual(old.count(before), 1)
        for text in [t for pair in SWIFT for t in pair]:
            self.assertFalse(set(text.decode()) & set('"/\\\n'), 'needs JSON escaping')
        with self.assertRaises(RuntimeError):
            reverse_swift(old)

    def test_the_selftest_pins_the_same_wording(self):
        # GPTProfileSelftest undoes the same texts before its frozen hash.
        source = (ROOT / 'TelegramConcierge/CLI/GPTProfileSelftest.swift').read_text()
        pinned = source.split('static let bashWaitWording', 1)[1].split('\n    ]\n', 1)[0]
        for h in RULE['main']:
            pairs = [(b, a) for b, a in zip(*[iter(json.loads('[' + ','.join(
                '"' + s + '"' for s in pinned.split('"')[1::2]) + ']'))] * 2) if b in h['before'] and a in h['after']]
            self.assertEqual(len(pairs), 1, h['before'][:60])
            self.assertEqual(h['before'].replace(*pairs[0]), h['after'])

    def test_wire_changes_only_the_texts(self):
        names = {name for name, variant in WIRE.items() if variant != 'none'}
        for filename in json.loads((grep.WIRE / 'r2-provenance.json').read_text())['files']:
            old = wire_fixtures(filename)
            snapshot = copy.deepcopy(old)
            new = migrate_wire_fixtures(old)
            self.assertEqual(old, snapshot)
            self.assertEqual({k for k in old if old[k] != new[k]}, names)
            for name in names:
                body = base64.b64decode(new[name]['body_base64'])
                for _, before, after in TEXTS:
                    body = body.replace(after.encode(), before.encode(), 1)
                self.assertEqual(encode(body), old[name]['body_base64'])
            with self.assertRaises(RuntimeError):
                compare(new, old)
            with self.assertRaises(RuntimeError):
                migrate_wire_fixtures(new)

    def test_lifecycle_reverses_only_the_texts(self):
        for filename in json.loads((grep.LIFE / 'r2-provenance.json').read_text())['files']:
            old = lifecycle_fixtures(filename)
            candidate = forward(old)
            self.assertEqual(sum(a != b for a, b in zip(old['captures'], candidate['captures'])),
                             sum(v != 'none' for v in LIFECYCLE.values()))
            snapshot = copy.deepcopy(candidate)
            self.assertEqual(reverse_candidate(candidate), old)
            self.assertEqual(candidate, snapshot)
            with self.assertRaises(RuntimeError):
                reverse_candidate(old)
            manual = next(c for c in candidate['captures'] if c['fixture'] == 'manual-0')
            manual['body'] = encode(base64.b64decode(manual['body']) + b' ')
            with self.assertRaises(RuntimeError):
                compare_lifecycle(old, reverse_candidate(candidate))

    def test_another_text_place_or_count_is_refused(self):
        life = forward(lifecycle_fixtures())
        item = next(c for c in life['captures'] if c['fixture'] == 'manual-0')
        body = base64.b64decode(item['body'])
        first, last = TEXTS[0][2].encode(), TEXTS[-1][2].encode()
        for bad in (body.replace(first, b''), body.replace(first, first + first), body.replace(b'240 seconds', b'250 seconds'),
                    body.replace(first, b'').replace(last, last + first), body.replace(b'"name":"bash"', b'"name":"shell"')):
            self.assertNotEqual(bad, body)
            item['body'] = encode(bad)
            with self.assertRaises((RuntimeError, ValueError)):
                reverse_candidate(life)
        item['body'] = encode(body)
        reverse_candidate(life)

    def test_closed_inventories(self):
        wire, life = wire_fixtures(), forward(lifecycle_fixtures())
        for changed in ({k: v for k, v in wire.items() if k != 'custom-model-0'}, {**wire, 'extra': wire['custom-model-0']},
                        {**wire, 'custom-model-0': wire['custom-model-6']}):
            with self.assertRaises(RuntimeError):
                migrate_wire_fixtures(changed)
        for captures in (life['captures'][1:], life['captures'] + life['captures'][:1]):
            with self.assertRaises(RuntimeError):
                reverse_candidate({'captures': captures})


if __name__ == '__main__':
    unittest.main()
