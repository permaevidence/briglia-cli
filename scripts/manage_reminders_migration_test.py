"""Byte-level controls for the manage_reminders text in both Chat Completions gates."""
import base64
import copy
import json
import re
import subprocess
import unittest
from pathlib import Path

import grep_description_migration_test as grep
from chat_lifecycle_baseline import compare as compare_lifecycle
from chat_wire_baseline import compare
from drop_gws_whatsapp_migration import RULE as DROPPED, forward as drop
from grep_description_migration import AFTER as GREP_AFTER, BEFORE as GREP_BEFORE, migrate_wire_fixtures as migrate_grep
from manage_reminders_migration import (LIFECYCLE, NAME, RULE, TOOLS, WIRE, migrate_wire_fixtures,
    reverse_candidate, reverse_swift)
from bash_waits_migration import reverse_swift as reverse_waits
from log_text_migration import reverse_swift as reverse_log

ROOT = Path(__file__).resolve().parent.parent
MODELS = 'TelegramConcierge/Models/ToolModels.swift'
BEFORE_REVISION = '411626ae7d71f364a07e76ec2d7f50566c86192f'   # v0.2.86
encode = grep.encode


def tool_from_swift(source, shell, subagents):
    """The tool object as the app encodes it, built from the Swift literals."""
    section = source.split('static var manageReminders: ToolDefinition {', 1)[1].split('// MARK: - Conversation History Tool', 1)[0]
    values = {'PlatformShell.name': shell, 'AssistantProfile.commandPrefix': 'briglia'}
    for note in ('triageSessionNote', 'laneParityNote'):
        choice = section.split(f'let {note} = subagentsEnabled', 1)[1]
        on, off = re.match(r'\s*\? "(.*)"\n\s*: "(.*)"\n', choice).groups()
        values[note] = on if subagents else off

    def text(literal):
        return json.loads('"' + re.sub(r'\\\(([^)]*)\)', lambda m: values[m.group(1)], literal) + '"')

    string = r'"((?:[^"\\]|\\.)*)"'
    properties = {}
    for m in re.finditer(string + r': ParameterProperty\(\n(.*?)\n {20}\)', section, re.S):
        body = m.group(2)
        entry = {'type': re.search('type: ' + string, body).group(1),
                 'description': text(re.search('description: ' + string, body).group(1))}
        allowed = re.search(r'enumValues: (\[.*\])', body)
        if allowed:
            entry['enum'] = json.loads(allowed.group(1))
        items = re.search(r'items: ArrayItemsSchema\(type: ' + string, body)
        if items:
            entry['items'] = {'type': items.group(1)}
        properties[m.group(1)] = entry
    head = section.split('parameters: FunctionParameters(', 1)[0]
    tool = {'type': 'function', 'function': {
        'name': 'manage_reminders', 'description': text(re.search(r'\bdescription: ' + string, head).group(1)),
        'parameters': {'type': 'object', 'properties': properties, 'required': ['action']}}}
    # Foundation: sorted keys, plain Unicode, escaped slashes.
    return json.dumps(tool, sort_keys=True, ensure_ascii=False, separators=(',', ':')).replace('/', '\\/').encode()


def wire_fixtures(filename='local-darwin-arm64-r2.json'):
    return migrate_grep(grep.wire_fixtures(filename))


def lifecycle_fixtures(filename='local-darwin-arm64-r2.json'):
    """The reviewed references with this tool's text brought to v0.2.86."""
    data = grep.lifecycle_fixtures(filename)
    for c in data['captures']:
        body = base64.b64decode(c['body']).replace(GREP_BEFORE, GREP_AFTER)
        if c['fixture'] in DROPPED['lifecycle_captures']['reminder_auth'] and b'gws login' in body:
            body = drop(body, 'reminder_auth')
        c['body'] = encode(body)
    return data


def forward(data):
    """What the new version sends, from requests of the previous one."""
    result = copy.deepcopy(data)
    for c in result['captures']:
        body = base64.b64decode(c['body'])
        for before, after in TOOLS.values():
            body = body.replace(before, after)
        c['body'] = encode(body)
    return result


class ManageRemindersMigrationTests(unittest.TestCase):
    def test_both_versions_are_the_swift_source(self):
        old = subprocess.check_output(['git', 'show', f'{BEFORE_REVISION}:{MODELS}'], cwd=ROOT)
        new = reverse_waits(reverse_log((ROOT / MODELS).read_bytes()))
        self.assertEqual(reverse_swift(new), old)
        with self.assertRaises(RuntimeError):
            reverse_swift(old)
        self.assertEqual(set(TOOLS), {f'{s}-{v}' for s in ('zsh', 'bash') for v in ('subagents', 'no_subagents')})
        for name, (before, after) in TOOLS.items():
            shell, variant = name.split('-', 1)
            for source, wire in ((old, before), (new, after)):
                self.assertEqual(tool_from_swift(source.decode(), shell, variant == 'subagents'), wire, name)

    def test_wire_only_the_tool_changes(self):
        names = {name for name, variant in WIRE.items() if variant != 'none'}
        self.assertEqual((len(WIRE), len(names)), (91, 35))
        for filename in json.loads((grep.WIRE / 'r2-provenance.json').read_text())['files']:
            old = wire_fixtures(filename)
            snapshot = copy.deepcopy(old)
            new = migrate_wire_fixtures(old)
            self.assertEqual(old, snapshot)
            self.assertEqual({k for k in old if old[k] != new[k]}, names)
            shell = 'bash' if 'linux' in filename else 'zsh'
            for name in names:
                before, after = TOOLS[f'{shell}-{WIRE[name]}']
                body = base64.b64decode(old[name]['body_base64'])
                self.assertEqual(body.count(before), 1)
                self.assertEqual(new[name], dict(old[name], body_base64=encode(body.replace(before, after, 1))))
            with self.assertRaises(RuntimeError):
                compare(new, old)
            with self.assertRaises(RuntimeError):
                migrate_wire_fixtures(new)

    def test_lifecycle_reverses_only_the_tool(self):
        self.assertEqual((len(LIFECYCLE), sum(v != 'none' for v in LIFECYCLE.values())), (49, 16))
        for filename in json.loads((grep.LIFE / 'r2-provenance.json').read_text())['files']:
            old = lifecycle_fixtures(filename)
            candidate = forward(old)
            snapshot = copy.deepcopy(candidate)
            self.assertEqual(reverse_candidate(candidate), old)
            self.assertEqual(candidate, snapshot)
            with self.assertRaises(RuntimeError):
                reverse_candidate(old)
            manual = next(c for c in candidate['captures'] if c['fixture'] == 'manual-0')
            manual['body'] = encode(base64.b64decode(manual['body']) + b' ')
            with self.assertRaises(RuntimeError):
                compare_lifecycle(old, reverse_candidate(candidate))

    def test_wrong_text_count_or_platform_fails_both_ways(self):
        life = forward(lifecycle_fixtures())
        manual = next(c for c in life['captures'] if c['fixture'] == 'manual-0')
        wire = wire_fixtures()
        before, after = TOOLS['zsh-subagents']
        for migrate, data, item, field, old, new, other in (
                (migrate_wire_fixtures, wire, wire['custom-model-6'], 'body_base64', before, after, TOOLS['bash-subagents'][0]),
                (reverse_candidate, life, manual, 'body', after, before, TOOLS['bash-subagents'][1])):
            body = base64.b64decode(item[field])
            for bad in (body.replace(old + b',', b'').replace(b',' + old, b''), body.replace(old, old + b',' + old), body.replace(old, new),
                        body.replace(old, old + b',' + new), body.replace(NAME, b'"name":"other"'),
                        body.replace(old, old.replace(b'UUID', b'uuid')),
                        body.replace(old, TOOLS['zsh-no_subagents'][0 if old == before else 1]),
                        body.replace(old, other)):
                self.assertNotEqual(bad, body)
                item[field] = encode(bad)
                with self.assertRaises((RuntimeError, ValueError)):
                    migrate(data)
            item[field] = encode(body)
            migrate(data)

    def test_closed_inventories(self):
        wire = wire_fixtures()
        life = forward(lifecycle_fixtures())
        captures = life['captures']
        for name in ('custom-model-0', 'custom-model-6'):
            with self.assertRaises(RuntimeError):
                migrate_wire_fixtures({k: v for k, v in wire.items() if k != name})
            with self.assertRaises(RuntimeError):
                migrate_wire_fixtures({**wire, 'extra': wire[name]})
        with self.assertRaises(RuntimeError):
            migrate_wire_fixtures({**wire, 'custom-model-0': wire['custom-model-6']})
        with self.assertRaises(RuntimeError):
            reverse_candidate({'captures': captures[1:]})
        with self.assertRaises(RuntimeError):
            reverse_candidate({'captures': captures + captures[:1]})


if __name__ == '__main__':
    unittest.main()
