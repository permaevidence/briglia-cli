import base64
import copy
import json
import re
import unittest
from pathlib import Path
from chat_wire_baseline import compare
from read_file_description_migration import migrate_wire_fixtures as read_file
from reasoning_history_removal_migration import migrate_wire_fixtures as reasoning
from chronology_wire_migration import migrate_wire_fixtures as chronology
from web_subagent_r2_wire_migration import migrate_wire_fixtures as web, swift_bytes
from harness_identity_migration import migrate_wire_fixtures as identity
from agents_md_migration import migrate_wire_fixtures as agents_md
from image_explicit_send_migration import migrate_wire_fixtures as image
from drop_gws_whatsapp_migration import migrate_wire_fixtures as gws
from toolchain_hint_migration import (RULE, ANCHOR, BULLET, FOLLOW, MARKER, forward, reverse,
    migrate_wire_fixtures, reverse_candidate)

SOURCE = Path(__file__).resolve().parent.parent / 'TelegramConcierge'
WIRE = set(RULE['wire_fixtures'])
LIFE = set(RULE['lifecycle_captures'])
# The subagent captures share the prompt builder, not the bullet (main lane only).
SUBAGENT = {'subagent-forced-retry-0', 'subagent-forced-retry-1', 'subagent-forced-retry-2', 'subagent-midrun-0', 'subagent-midrun-2'}


def swift_bullet():
    """The bullet as the Swift source builds it: the string literals of
    `shellToolsBullet`'s return expression, concatenated, `\\n` unescaped."""
    text = (SOURCE / 'Services/OpenRouterService+Preparation.swift').read_text()
    start = text.index('static func shellToolsBullet(lane: AffinityLane?) -> String {')
    body = text[start:text.index('\n    }\n', start)]
    expression = body[body.rindex('return '):]       # the last return: the bullet (the guard's is empty)
    pieces = re.findall(r'"((?:[^"\\]|\\.)*)"', expression)
    return ''.join(pieces).replace('\\n', '\n')


class ToolchainHintMigrationTests(unittest.TestCase):
    def fixtures(self, name='local-darwin-arm64-r2.json', os_name='Mac'):
        original = json.loads((Path(__file__).parent / 'fixtures/chat-wire' / name).read_text())['fixtures']
        return gws(image(agents_md(identity(web(chronology(reasoning(read_file(original)))), os_name))))

    def test_rule_is_one_exact_insertion(self):
        self.assertEqual((len(WIRE), len(LIFE)), (35, 16))
        self.assertFalse(LIFE & SUBAGENT)
        self.assertEqual(WIRE, {f'{m}-{i}' for m in ('glm-5.3', 'kimi-k3', 'kimi-k2.7-code', 'qwen3.8-max', 'custom-model',
                                                    'local-model', 'anthropic_claude-sonnet-4') for i in range(6, 11)})
        self.assertTrue(RULE['anchor'].endswith('\n') and RULE['bullet'].endswith('\n') and RULE['follow'].startswith('\n'))
        self.assertTrue(RULE['bullet'].startswith('- ') and RULE['bullet'].count('\n') == 1)
        self.assertIn('briglia-toolchain status', RULE['bullet'])
        self.assertIn('python3 -m pip install', RULE['bullet'])
        self.assertNotIn('"', RULE['bullet'])
        self.assertEqual(RULE['bullet'].count("Briglia's own tools come first"), 1)

    def test_rule_matches_the_source(self):
        self.assertEqual(swift_bullet(), RULE['bullet'])
        text = (SOURCE / 'Services/OpenRouterService+Preparation.swift').read_text()
        # The bullet's line sits right after the remote-repos bullet, before the blank line.
        self.assertEqual(text.count('use the gh CLI.\n            \\(Self.shellToolsBullet(lane: lane))\n            For simple questions'), 1)
        # The main agent's lane only, and only where tool packs exist.
        self.assertIn('guard lane == .main, PackPlatform.current != nil else { return "" }', text)
        self.assertIn('        editing: EditingConfig = .standard,\n        lane: AffinityLane? = nil\n    ) -> PreparedConversation {', text)
        # Every request builder passes its own lane; the token estimates (the main agent's) pass .main.
        service = (SOURCE / 'Services/OpenRouterService.swift').read_text()
        self.assertEqual(service.count('persona: persona, editing: context.editing, lane: lane'), 2)
        self.assertEqual(service.count('prepareConversation('), 2)
        estimate = (SOURCE / 'Services/ActiveTurnCompaction.swift').read_text()
        self.assertEqual(estimate.count('persona: persona, editing: editing, lane: .main)'), 1)
        self.assertEqual(estimate.count('prepareConversation('), 1)

    def test_frozen_bodies_change_only_by_the_insertion(self):
        for filename, os_name in [('local-darwin-arm64-r2.json', 'Mac'),
                                  ('ci-darwin-arm64-r2.json', 'Mac'),
                                  ('ci-linux-x86_64-r2.json', 'Linux')]:
            old = self.fixtures(filename, os_name)
            snapshot = copy.deepcopy(old)
            new = migrate_wire_fixtures(old)
            self.assertEqual(old, snapshot)
            self.assertEqual(len(new), 91)
            changed = set()
            for key in old:
                before = base64.b64decode(old[key]['body_base64'])
                after = base64.b64decode(new[key]['body_base64'])
                if before != after:
                    changed.add(key)
                    self.assertEqual(reverse(after), before)
                    self.assertEqual(len(after) - len(before), len(BULLET))
                    self.assertEqual(after.count(ANCHOR + BULLET + FOLLOW), 1)
                    json.loads(after)
                self.assertEqual(new[key] | {'body_base64': old[key]['body_base64']}, old[key])
            self.assertEqual(changed, WIRE)
            compare(new, copy.deepcopy(new))
            with self.assertRaises(RuntimeError): compare(new, old)
            with self.assertRaises(RuntimeError): migrate_wire_fixtures(new)      # applied twice

    def test_the_insertion_alone_and_in_context(self):
        body = base64.b64decode(self.fixtures()[sorted(WIRE)[0]]['body_base64'])
        once = forward(body)
        self.assertEqual(reverse(once), body)
        with self.assertRaises(RuntimeError): forward(once)                         # already applied
        with self.assertRaises(RuntimeError): reverse(body)                         # not applied
        doubled = body.replace(ANCHOR, ANCHOR + ANCHOR, 1)
        with self.assertRaises(RuntimeError): forward(doubled)                      # duplicate anchor
        no_blank = body.replace(ANCHOR + FOLLOW, ANCHOR + FOLLOW[2:], 1)
        with self.assertRaises(RuntimeError): forward(no_blank)                     # wrong context
        moved = once.replace(ANCHOR + BULLET, ANCHOR, 1).replace(b'"model":', b'"model":"' + BULLET + b'","x":', 1)
        with self.assertRaises(RuntimeError): reverse(moved)                        # bullet elsewhere
        extra = once.replace(b'"model":', b'"model":"' + ANCHOR + b'","x":', 1)
        with self.assertRaises(RuntimeError): reverse(extra)                        # a second, bare anchor

    def test_inventory_changes_fail(self):
        fixtures = self.fixtures()
        fixtures.pop(sorted(WIRE)[0])
        with self.assertRaises(RuntimeError): migrate_wire_fixtures(fixtures)
        fixtures = self.fixtures()
        outside = next(k for k in fixtures if k not in WIRE)
        fixtures[outside] = copy.deepcopy(fixtures[sorted(WIRE)[0]])
        with self.assertRaises(RuntimeError): migrate_wire_fixtures(fixtures)
        fixtures = self.fixtures()
        body = base64.b64decode(fixtures[outside]['body_base64'])
        fixtures[outside]['body_base64'] = base64.b64encode(body + b' ' + MARKER).decode()
        with self.assertRaises(RuntimeError): migrate_wire_fixtures(fixtures)

    def test_unrelated_mutations_are_not_hidden(self):
        expected = migrate_wire_fixtures(self.fixtures())
        mutant = copy.deepcopy(expected)
        key = sorted(WIRE)[0]
        obj = json.loads(base64.b64decode(mutant[key]['body_base64']))
        obj['model'] = 'unreviewed-model'
        mutant[key]['body_base64'] = base64.b64encode(swift_bytes(obj)).decode()
        with self.assertRaises(RuntimeError): compare(expected, mutant)

    def test_lifecycle_reverse_over_the_frozen_captures(self):
        for name in ['ci-darwin-arm64-r2.json', 'ci-linux-x86_64-r2.json', 'local-darwin-arm64-r2.json',
                     'ci-darwin-arm64-r2-image20261130.json']:
            data = json.loads((Path(__file__).parent / 'fixtures/chat-lifecycle' / name).read_text())['fixtures']
            reference = {c['fixture']: base64.b64decode(c['body']) for c in data['captures']}
            # The frozen evidence: the remote-repos bullet in 22 reference
            # captures (the 16 main-agent ones, the 5 subagent ones, and
            # loop-exhausted-1, which the candidate no longer sends).
            names = {n for n, b in reference.items() if (ANCHOR + FOLLOW) in b}
            self.assertEqual(names - {'loop-exhausted-1'}, LIFE | SUBAGENT, name)
            captures = []
            for n, b in sorted(reference.items()):
                if n == 'loop-exhausted-1':
                    continue
                cand = forward(b) if n in LIFE else b
                captures.append({'fixture': n, 'body': base64.b64encode(cand).decode(), 'headers': {'x': n}})
            actual = {'captures': captures, 'observations': {'kept': True}}
            restored = reverse_candidate(actual)
            self.assertEqual(restored['observations'], {'kept': True})
            for c in restored['captures']:
                self.assertEqual(base64.b64decode(c['body']), reference[c['fixture']], c['fixture'])
                self.assertEqual(c['headers'], {'x': c['fixture']})
            missing = copy.deepcopy(actual); missing['captures'] = [c for c in missing['captures'] if c['fixture'] != 'manual-0']
            with self.assertRaises(RuntimeError): reverse_candidate(missing)
            unmigrated = copy.deepcopy(actual)
            first = next(c for c in unmigrated['captures'] if c['fixture'] == 'manual-0')
            first['body'] = base64.b64encode(reference['manual-0']).decode()
            with self.assertRaises(RuntimeError): reverse_candidate(unmigrated)
            stray = copy.deepcopy(actual)
            plain = next(c for c in stray['captures'] if c['fixture'] not in LIFE)
            plain['body'] = base64.b64encode(base64.b64decode(plain['body']) + MARKER).decode()
            with self.assertRaises(RuntimeError): reverse_candidate(stray)
            # A subagent capture that carries the bullet is not reviewed: refused.
            leaked = copy.deepcopy(actual)
            sub = next(c for c in leaked['captures'] if c['fixture'] in SUBAGENT)
            sub['body'] = base64.b64encode(forward(base64.b64decode(sub['body']))).decode()
            with self.assertRaises(RuntimeError): reverse_candidate(leaked)


if __name__ == '__main__':
    unittest.main()
