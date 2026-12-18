"""Byte-level controls for the grep description in both Chat Completions gates."""
import base64
import copy
import json
import unittest
from pathlib import Path

import toolchain_hint_migration as hint
from agents_md_migration import migrate_wire_fixtures as agents
from chat_lifecycle_baseline import compare as compare_lifecycle
from chat_wire_baseline import compare
from chronology_wire_migration import migrate_wire_fixtures as chronology
from drop_gws_whatsapp_migration import migrate_wire_fixtures as drop
from grep_description_migration import BEFORE, AFTER, migrate_wire_fixtures, reverse_candidate
from harness_identity_migration import migrate_wire_fixtures as identity
from image_explicit_send_migration import migrate_wire_fixtures as image
from read_file_description_migration import migrate_wire_fixtures as read_file
from reasoning_history_removal_migration import migrate_wire_fixtures as reasoning
from web_subagent_r2_wire_migration import migrate_wire_fixtures as web


ROOT = Path(__file__).resolve().parent
WIRE = ROOT / 'fixtures/chat-wire'
LIFE = ROOT / 'fixtures/chat-lifecycle'


def encode(body):
    return base64.b64encode(body).decode()


def wire_fixtures(filename='local-darwin-arm64-r2.json'):
    frozen = json.loads((WIRE / filename).read_text())['fixtures']
    platform = 'Linux' if 'linux' in filename else 'Mac'
    previous = identity(web(chronology(reasoning(read_file(frozen)))), platform)
    return hint.migrate_wire_fixtures(drop(image(agents(previous))))


def lifecycle_fixtures(filename='local-darwin-arm64-r2.json'):
    data = json.loads((LIFE / filename).read_text())['fixtures']
    # Mirror the candidate inventory. R4 eliminated one request and R5 added two.
    captures = [c for c in data['captures'] if c['fixture'] != 'loop-exhausted-1']
    templates = json.loads((LIFE / 'newest-turn-protection-r5.json').read_text())['captures']
    for name in ('automatic-protected-0', 'exhausted-protected-0'):
        captures.append({'fixture': name, 'body': templates[name]['body_template_base64']})
    data['captures'] = captures
    for c in captures:
        if c['fixture'] in hint.RULE['lifecycle_captures']:
            c['body'] = encode(hint.forward(base64.b64decode(c['body'])))
    return data


def swift_description(with_hint):
    text = (ROOT.parent / 'TelegramConcierge/Models/ToolModels.swift').read_text()
    grep = text.split('static var grep: ToolDefinition {', 1)[1]
    hint_literal = grep.split('let agentHint = subagentsEnabled', 1)[1].split('?', 1)[1].splitlines()[0].strip()
    literal = grep.split('name: "grep",', 1)[1].split('description: ', 1)[1].splitlines()[0].rstrip(',')
    return json.loads(literal.replace(r'\(agentHint)', hint_literal[1:-1] if with_hint else ''))


class GrepDescriptionMigrationTests(unittest.TestCase):
    def test_wire_only_the_reviewed_sentence_and_both_swift_variants(self):
        names = set(hint.RULE['wire_fixtures'])
        self.assertEqual(len(names), 35)
        descriptions = {flag: swift_description(flag) for flag in (False, True)}
        self.assertNotEqual(descriptions[True], descriptions[False])
        for filename in json.loads((WIRE / 'r2-provenance.json').read_text())['files']:
            old = wire_fixtures(filename)
            snapshot = copy.deepcopy(old)
            new = migrate_wire_fixtures(old)
            self.assertEqual(old, snapshot)
            self.assertEqual(len(new), 91)
            self.assertEqual({k for k in old if old[k] != new[k]}, names)
            for name in names:
                body = base64.b64decode(old[name]['body_base64'])
                self.assertEqual(body.count(BEFORE), 1)
                expected = body.replace(BEFORE, AFTER, 1)
                self.assertEqual(new[name], dict(old[name], body_base64=encode(expected)))
                grep = [t['function']['description'] for t in json.loads(expected)['tools']
                        if t['function']['name'] == 'grep']
                self.assertEqual(grep, [descriptions[not name.endswith('-7')]])
            with self.assertRaises(RuntimeError):
                compare(new, old)
            with self.assertRaises(RuntimeError):
                migrate_wire_fixtures(new)

    def test_lifecycle_reverses_only_the_candidate_sentence(self):
        names = set(hint.RULE['lifecycle_captures'])
        self.assertEqual(len(names), 16)
        for filename in json.loads((LIFE / 'r2-provenance.json').read_text())['files']:
            old = lifecycle_fixtures(filename)
            candidate = copy.deepcopy(old)
            self.assertEqual(len(candidate['captures']), 49)
            for c in candidate['captures']:
                body = base64.b64decode(c['body'])
                self.assertEqual(body.count(BEFORE), int(c['fixture'] in names))
                c['body'] = encode(body.replace(BEFORE, AFTER, 1))
            snapshot = copy.deepcopy(candidate)
            restored = reverse_candidate(candidate)
            self.assertEqual(candidate, snapshot)
            self.assertEqual(restored, old)
            with self.assertRaises(RuntimeError):
                reverse_candidate(restored)
            # Even an unrelated whitespace byte must survive the reversal.
            manual = next(c for c in candidate['captures'] if c['fixture'] == 'manual-0')
            manual['body'] = encode(base64.b64decode(manual['body']) + b' ')
            changed = reverse_candidate(candidate)
            with self.assertRaises(RuntimeError):
                compare_lifecycle(old, changed)

    def test_wrong_place_count_or_version_fails_both_ways(self):
        wire = wire_fixtures()
        life = lifecycle_fixtures()
        for c in life['captures']:
            c['body'] = encode(base64.b64decode(c['body']).replace(BEFORE, AFTER))
        manual = next(c for c in life['captures'] if c['fixture'] == 'manual-0')
        for migrate, data, item, field, old, new in [
                (migrate_wire_fixtures, wire, wire['custom-model-6'], 'body_base64', BEFORE, AFTER),
                (reverse_candidate, life, manual, 'body', AFTER, BEFORE)]:
            body = base64.b64decode(item[field])
            for bad in (body.replace(old, b''), body.replace(old, old + old),
                        body.replace(old, new), body.replace(old, old + new),
                        body.replace(b'"name":"grep"', b'"name":"other"'),
                        body.replace(b'"name":"glob"', b'"name":"grep"'),
                        body.replace(b'A powerful search', b'A changed search'),
                        body.replace(old, b'').replace(b'{', b'{"elsewhere":"' + old + b'",', 1)):
                item[field] = encode(bad)
                with self.assertRaises(RuntimeError):
                    migrate(data)
            item[field] = encode(body)

    def test_closed_inventories(self):
        wire = wire_fixtures()
        for name in ('custom-model-0', 'custom-model-6'):
            with self.assertRaises(RuntimeError):
                migrate_wire_fixtures({k: v for k, v in wire.items() if k != name})
        for name in ('extra', 'custom-model-0', 'custom-model-7'):
            with self.assertRaises(RuntimeError):
                migrate_wire_fixtures({**wire, name: wire['custom-model-6']})
        life = lifecycle_fixtures()
        captures = life['captures']
        for c in captures:
            c['body'] = encode(base64.b64decode(c['body']).replace(BEFORE, AFTER))
        for name in ('manual-0', 'subagent-midrun-0'):
            with self.assertRaises(RuntimeError):
                reverse_candidate({'captures': [c for c in captures if c['fixture'] != name]})
        with self.assertRaises(RuntimeError):
            reverse_candidate({'captures': captures + captures[:1]})
        subagent = next(c for c in captures if c['fixture'] == 'subagent-midrun-0')
        for sentence in (BEFORE, AFTER):
            subagent['body'] = encode(b'{"elsewhere":"' + sentence + b'"}')
            with self.assertRaises(RuntimeError):
                reverse_candidate(life)


if __name__ == '__main__':
    unittest.main()
