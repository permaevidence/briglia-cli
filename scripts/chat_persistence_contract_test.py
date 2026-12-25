#!/usr/bin/env python3
import unittest
import tempfile
import json
import subprocess
from unittest.mock import patch
import chat_persistence_contract as contract
from pathlib import Path
from chat_persistence_contract import ROOT, digest, FILES, REGIONS, verify
import cm_split_paths as cmp

class ContractTests(unittest.TestCase):
    def test_current(self):
        verify()

    def test_additive_manifest_is_exact_and_optional(self):
        # Exercise the current additive fallback, without editing either frozen manifest.
        with tempfile.TemporaryDirectory() as folder:
            alternate = Path(folder) / 'responses.json'
            actual = json.loads(contract.GPT_PATCH_MANIFEST.read_text())
            with patch.object(contract, 'GPT_PATCH_MANIFEST', alternate):
                alternate.write_text(json.dumps(actual))
                verify()
                for field in ['source', 'sha256']:
                    wrong = json.loads(json.dumps(actual))
                    if field == 'source': wrong[field] = 'wrong-source'
                    else: wrong[field][FILES[0]] = '0' * 64
                    alternate.write_text(json.dumps(wrong))
                    with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                        verify()
                alternate.unlink()
                with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                    verify() # An additive change cannot silently bypass P0 when its manifest is absent.
                tree = Path(folder) / 'pinned'
                from chat_wire_baseline import SOURCE
                for name in FILES + list(REGIONS):
                    dest = tree / name
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    dest.write_bytes(subprocess.check_output(['git', 'show', SOURCE + ':' + name], cwd=ROOT))
                verify(tree) # The original contract is still sufficient for P0.
                path = tree / FILES[0]
                path.write_bytes(path.read_bytes() + b'\n// unreviewed field\n')
                with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                    verify(tree)

    def test_nil_fields_are_visible(self):
        sources = {p: (ROOT / p).read_bytes() for p in FILES + list(REGIONS)}
        original = digest(sources.__getitem__)
        for path in REGIONS:
            mutated = dict(sources)
            openers = [REGIONS[path][0].encode()]
            if path == cmp.MAIN:  # either spelling (0.2.59 split may promote it)
                openers.append(openers[0].replace(b'private ', b'', 1))
            hits = [o for o in openers if o in mutated[path]]
            self.assertEqual(len(hits), 1, path)
            mutated[path] = mutated[path].replace(hits[0], hits[0] + b'\n    var newField: String? = nil', 1)
            self.assertNotEqual(original, digest(mutated.__getitem__), path)
        for path in FILES:
            mutated = dict(sources)
            mutated[path] += b'\n// New persisted field or encoder extension requires review.\n'
            self.assertNotEqual(original, digest(mutated.__getitem__), path)

    def test_guard_refuses_optional_field_without_serialized_value(self):
        # An absent optional would be invisible in every raw fixture; exercise
        # the actual manifest verifier, not just the digest comparison helper.
        with tempfile.TemporaryDirectory() as folder:
            tree = Path(folder)
            for name in FILES + list(REGIONS):
                dest = tree / name
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes((ROOT / name).read_bytes())
            # The current candidate also requires the two room source files.
            for name in contract.ROOM_FILES:
                (tree / name).write_bytes((ROOT / name).read_bytes())
            verify(tree)
            path = tree / 'TelegramConcierge/Models/Message.swift'
            text = path.read_text()
            anchor = 'struct Message: Identifiable, Codable, Equatable {'
            self.assertEqual(text.count(anchor), 1)
            path.write_text(text.replace(anchor, anchor + '\n    var silentOptional: String? = nil'))
            with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                verify(tree)


START_P = '    private struct ContextUsageSnapshot: Codable {'
START_I = '    struct ContextUsageSnapshot: Codable {'
END_P = '    private struct ToolAwareResponse {'
END_I = '    struct ToolAwareResponse {'


class SplitSpellingTests(unittest.TestCase):
    """0.2.59 ConversationManager split (plan v3 §6.1, D5): restore the original
    `private ` spelling of the start anchor before hashing, accept either spelling
    of each anchor independently, never normalise any other byte."""

    @classmethod
    def setUpClass(cls):
        from chat_wire_baseline import SOURCE
        cls.snapshots = {
            # historical (P0 / 7e8328c6 manifests) and current (orprovider / 53b709e5)
            'historical': subprocess.check_output(['git', 'show', SOURCE + ':' + cmp.MAIN], cwd=ROOT).decode(),
            'current': subprocess.check_output(['git', 'show', '59860aa:' + cmp.MAIN], cwd=ROOT).decode(),
        }
        cls.expected = {k: contract.cm_segment(lambda p, t=t: t.encode() if p == cmp.MAIN else (_ for _ in ()).throw(FileNotFoundError(p)))
                        for k, t in cls.snapshots.items()}
        cls.hashes = {k: __import__('hashlib').sha256(v.encode()).hexdigest()[:8] for k, v in cls.expected.items()}

    def seg(self, files):
        def read(p):
            if p not in files: raise FileNotFoundError(p)
            return files[p].encode()
        return contract.cm_segment(read)

    def spelled(self, text, start, end):
        return text.replace(START_P, start, 1).replace(END_P, end, 1)

    def test_reference_hashes(self):
        self.assertEqual(self.hashes, {'historical': '7e8328c6', 'current': '53b709e5'})

    def test_all_spelling_combinations_hash_identically(self):
        n = 0
        for name, text in self.snapshots.items():
            for start in (START_P, START_I):
                for end in (END_P, END_I):
                    self.assertEqual(self.seg({cmp.MAIN: self.spelled(text, start, end)}), self.expected[name], (name, start, end))
                    n += 1
        self.assertEqual(n, 8)

    def assertRefused(self, files, msg=None):
        with self.assertRaises(RuntimeError, msg=msg):
            self.seg(files)

    def assertChanged(self, files, name, msg=None):
        try:
            got = self.seg(files)
        except RuntimeError:
            return
        self.assertNotEqual(got, self.expected[name], msg)

    def test_failures(self):
        for name, text in self.snapshots.items():
            region = self.expected[name]
            promoted = self.spelled(text, START_I, END_I)
            for t in (text, promoted):
                # changed field, type, CodingKey, encoder body, interior whitespace
                for old, new in (('let ', 'var '), ('Int', 'Int64'), ('case ', 'case renamed, '), ('encode(', 'encodeIfPresent(')):
                    if old in region[60:]:
                        i = t.index(region[60:]) if region[60:] in t else None
                        if i is None:
                            continue
                        body = region[60:]
                        self.assertChanged({cmp.MAIN: t.replace(body, body.replace(old, new, 1), 1)}, name, (name, old))
                body = region[60:]
                self.assertChanged({cmp.MAIN: t.replace(body, body.replace('\n', '\n ', 1), 1)}, name, 'interior whitespace')
            # a promoted spelling of any other line inside the region (synthetic: the real ones have none)
            synth = text.replace(START_P, START_P + '\n        private var synthetic = 0', 1)
            synth_promoted = text.replace(START_P, START_I + '\n        var synthetic = 0', 1)
            self.assertNotEqual(self.seg({cmp.MAIN: synth}), self.seg({cmp.MAIN: synth_promoted}), 'interior promotion must change the hash')
            # duplicated anchor; duplicate variants of one anchor; reversed anchors
            self.assertRefused({cmp.MAIN: text + START_P + '\n'}, 'duplicated start')
            self.assertRefused({cmp.MAIN: text + END_I + '\n'}, 'duplicate end variants')
            self.assertRefused({cmp.MAIN: promoted + START_P + '\n'}, 'duplicate start variants')
            i, j = text.index(START_P), text.index(END_P)
            seg_text, end_line = text[i:j], END_P + '\n'
            reversed_text = text[:i] + text[j:j + len(end_line)] + seg_text + text[j + len(end_line):]
            self.assertRefused({cmp.MAIN: reversed_text}, 'reversed anchors')
            # region moved to another (split) file, or removed from main
            other = cmp.split_path('Persistence', 'conventional')
            rest = text[:i] + text[j:]
            self.assertRefused({cmp.MAIN: rest, other: seg_text}, 'moved to a split file')
            self.assertRefused({cmp.MAIN: text, other: START_I + '\n'}, 'anchor copy in a split file')
            self.assertRefused({cmp.MAIN: text.replace(seg_text, '', 1)}, 'removed from main')
            # anchor not at a line start
            self.assertRefused({cmp.MAIN: text.replace(START_P, '//' + START_P, 1)}, 'commented anchor')


class DiscoveryWordingTests(unittest.TestCase):
    def setUp(self):
        import grep_description_migration as migration
        self.before, self.after = migration.BEFORE, migration.AFTER
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.tree = Path(folder.name)
        # These literal hashes and the reversal to GPT patch require the exact
        # v0.2.85 inputs. Only the historical test setup needs Git history.
        revision = '49b7b511fb4d207762bc6bab276dee7e740f2167'
        for name in FILES + list(REGIONS):
            dest = self.tree / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(subprocess.check_output(['git', 'show', revision + ':' + name], cwd=ROOT))
        self.path = self.tree / FILES[1]
        self.candidate = self.path.read_bytes()
        self.assertEqual(self.candidate.count(self.after), 1)
        self.assertNotIn(self.before, self.candidate)

    def test_raw_digest_and_intact_original(self):
        def raw():
            return digest(lambda name: (self.tree / name).read_bytes())

        self.assertEqual(raw()[FILES[1]], '4ef41485a0cd50c1e05f0ae60a5cf08114812b99a2da04f5d3663e9f9221fd2e')
        verify(self.tree)
        self.assertEqual(self.path.read_bytes(), self.candidate)
        self.path.write_bytes(self.candidate.replace(self.after, self.before, 1))
        self.assertEqual(raw(), json.loads(contract.GPT_PATCH_MANIFEST.read_text())['sha256'])
        with patch.dict('sys.modules', {'grep_description_migration': None}):
            verify(self.tree)

    def test_only_the_reviewed_sentence_in_place(self):
        left, right = self.candidate.split(self.after)
        for name, content in (
            ('missing', left + right),
            ('altered', left + self.after[:-1] + right),
            ('duplicated', self.candidate + self.after),
            ('moved', left + right + self.after),
            ('both spellings', self.candidate + self.before),
            ('extra byte', self.candidate + b' '),
        ):
            with self.subTest(name=name):
                self.path.write_bytes(content)
                with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                    verify(self.tree)

    def test_migration_does_not_cover_an_extra_persisted_field(self):
        name = 'TelegramConcierge/Services/SubagentSessionRegistry.swift'
        path = self.tree / name
        start = REGIONS[name][0].encode()
        data = path.read_bytes()
        self.assertEqual(data.count(start), 1)
        path.write_bytes(data.replace(start, start + b'\n        var silentOptional: String? = nil', 1))
        with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
            verify(self.tree)

    def test_candidate_pin_precedes_reversal(self):
        # A widened rule could otherwise erase an extra byte and restore the exact original.
        widened = self.after + b' '
        self.path.write_bytes(self.candidate.replace(self.after, widened, 1))
        with patch('grep_description_migration.AFTER', widened):
            with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                verify(self.tree)

    def test_missing_or_malformed_migration(self):
        with patch.dict('sys.modules', {'grep_description_migration': None}):
            with self.assertRaises(ImportError):
                verify(self.tree)
        for field, value in (('AFTER', b''), ('AFTER', self.before), ('BEFORE', self.after)):
            with self.subTest(field=field, value=value), patch('grep_description_migration.' + field, value):
                with self.assertRaisesRegex(RuntimeError, 'Invalid grep description migration'):
                    verify(self.tree)

    def test_original_pin_is_independent_of_reference(self):
        import hashlib
        wrong = self.before + b' '
        restored = self.candidate.replace(self.after, wrong, 1)
        reference = json.loads(contract.GPT_PATCH_MANIFEST.read_text())
        reference['sha256'][FILES[1]] = hashlib.sha256(restored).hexdigest()
        with patch('grep_description_migration.BEFORE', wrong), patch.object(contract, 'GPT_PATCH_MANIFEST') as manifest:
            manifest.read_text.return_value = json.dumps(reference)
            with self.assertRaisesRegex(RuntimeError, 'did not restore'):
                verify(self.tree)

    def test_only_exact_gpt_patch_reference(self):
        # Even another historical slot holding the correct map cannot authorize the migration.
        original = contract.GPT_PATCH_MANIFEST
        with patch.object(contract, 'P2_MANIFEST', original), patch.object(contract, 'GPT_PATCH_MANIFEST') as manifest:
            for key, value in ((FILES[1], contract._TOOL_MODELS_DISCOVERY),
                               (FILES[1], '0' * 64), ('unexpected', '0' * 64)):
                with self.subTest(key=key, value=value):
                    reference = json.loads(original.read_text())
                    reference['sha256'][key] = value
                    manifest.read_text.return_value = json.dumps(reference)
                    with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                        verify(self.tree)


class RoomPersistenceTests(DiscoveryWordingTests):
    """Run the same migration mutations on real room bytes. Only the raw
    digest and the outcome of restoring the old sentence differ from v0.2.85."""

    # The room contract describes v0.2.86; the current tree is in
    # WatchersPersistenceTests.
    revision = '411626ae7d71f364a07e76ec2d7f50566c86192f'

    delivery = 'TelegramConcierge/Services/RoomDelivery.swift'
    rows = 'TelegramConcierge/Services/AssistantRoom.swift'

    def setUp(self):
        import grep_description_migration as migration
        self.before, self.after = migration.BEFORE, migration.AFTER
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.tree = Path(folder.name)
        names = FILES + list(REGIONS) + [self.delivery, self.rows]
        self.sources = {name: subprocess.check_output(['git', 'show', self.revision + ':' + name], cwd=ROOT) for name in names}
        for name, data in self.sources.items():
            dest = self.tree / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(data)
        self.path = self.tree / FILES[1]
        self.candidate = self.path.read_bytes()
        self.assertEqual(self.candidate.count(self.after), 1)
        self.assertNotIn(self.before, self.candidate)

    def test_raw_digest_and_intact_original(self):
        import hashlib
        from chat_wire_baseline import SOURCE
        raw = digest(self.sources.__getitem__)
        self.assertEqual(set(raw), set(FILES) | {name + '#declaration' for name in REGIONS})
        self.assertEqual(raw[FILES[1]], '84dbf7a68029b3da7cce2388f410e95a727abf337c67c1a797fb676129040d6b')
        room = json.loads(contract.ROOM_MANIFEST.read_text())
        self.assertEqual(room['source'], SOURCE)
        extra = {name: hashlib.sha256(self.sources[name]).hexdigest() for name in (self.delivery, self.rows)}
        self.assertEqual(room['sha256'], {**raw, **extra})
        with patch('subprocess.Popen', side_effect=AssertionError('verify must work without Git')):
            verify(self.tree)
        for name, data in self.sources.items():
            self.assertEqual((self.tree / name).read_bytes(), data, name)
        restored = self.candidate.replace(self.after, self.before, 1)
        self.assertEqual(hashlib.sha256(restored).hexdigest(),
                         '657317ae4c5ac771c2328585e4a82b975ea12034e22d8f5628e2827417252e71')
        self.path.write_bytes(restored)
        with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
            verify(self.tree)

    def test_both_manifests_are_required_in_full(self):
        for slot in ('ROOM_MANIFEST', 'GPT_PATCH_MANIFEST'):
            original = getattr(contract, slot)
            reference = json.loads(original.read_text())
            hashes = reference['sha256']
            alternate = self.tree / original.name
            # No other historical slot can authorize either half of the chain.
            with patch.object(contract, slot, alternate), patch.object(contract, 'P2_MANIFEST', original):
                with self.subTest(slot=slot, case='absent'), self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                    verify(self.tree)
                alternate.write_text(json.dumps(reference))
                verify(self.tree)
                cases = {
                    'source': {**reference, 'source': 'wrong-source'},
                    'missing source': {'sha256': hashes},
                    'missing map': {'source': reference['source']},
                    'extra key': {**reference, 'sha256': {**hashes, 'unexpected': '0' * 64}},
                }
                for key, value in hashes.items():
                    incomplete = dict(hashes)
                    del incomplete[key]
                    cases['missing ' + key] = {**reference, 'sha256': incomplete}
                    for label, wrong in [('changed', '0' * 64), ('short', value[:-1]), ('long', value + '0')]:
                        cases[label + ' ' + key] = {**reference, 'sha256': {**hashes, key: wrong}}
                for case, candidate in cases.items():
                    with self.subTest(slot=slot, case=case):
                        alternate.write_text(json.dumps(candidate))
                        with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                            verify(self.tree)

    def test_room_manifest_cannot_authorize_a_widened_reversal(self):
        import hashlib
        widened = self.after + b' '
        edited = self.candidate.replace(self.after, widened, 1)
        self.path.write_bytes(edited)
        room = json.loads(contract.ROOM_MANIFEST.read_text())
        room['sha256'][FILES[1]] = hashlib.sha256(edited).hexdigest()
        alternate = self.tree / 'room.json'
        alternate.write_text(json.dumps(room))
        with patch.object(contract, 'ROOM_MANIFEST', alternate), patch('grep_description_migration.AFTER', widened):
            with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                verify(self.tree)

    def test_room_manifest_cannot_rebaseline_a_declaration(self):
        name = 'TelegramConcierge/Services/SubagentSessionRegistry.swift'
        start = REGIONS[name][0].encode()
        data = self.sources[name]
        self.assertEqual(data.count(start), 1)
        (self.tree / name).write_bytes(data.replace(start, start + b'\n        var silentOptional: String? = nil', 1))
        raw = digest(lambda path: (self.tree / path).read_bytes())
        room = json.loads(contract.ROOM_MANIFEST.read_text())
        key = name + '#declaration'
        self.assertNotEqual(room['sha256'][key], raw[key])
        room['sha256'][key] = raw[key]
        alternate = self.tree / 'room.json'
        alternate.write_text(json.dumps(room))
        with patch.object(contract, 'ROOM_MANIFEST', alternate):
            with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                verify(self.tree)

    def test_missing_room_sources_and_malformed_manifest(self):
        for name in (self.delivery, self.rows):
            with self.subTest(name=name):
                path = self.tree / name
                path.unlink()
                with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                    verify(self.tree)
                path.write_bytes(self.sources[name])
        alternate = self.tree / 'room.json'
        with patch.object(contract, 'ROOM_MANIFEST', alternate):
            for text in ('{', 'null', '[]', '{}'):
                with self.subTest(text=text):
                    alternate.write_text(text)
                    with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                        verify(self.tree)

    def test_each_file_and_declaration_rejects_one_byte(self):
        for name, data in self.sources.items():
            with self.subTest(name=name):
                # Insert inside each guarded region, including the promoted spelling.
                offset = len(data)
                if name in REGIONS:
                    anchor = (START_I if name == cmp.MAIN else REGIONS[name][0]).encode()
                    self.assertEqual(data.count(anchor), 1)
                    offset = data.index(anchor) + len(anchor)
                path = self.tree / name
                path.write_bytes(data[:offset] + b' ' + data[offset:])
                with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                    verify(self.tree)
                path.write_bytes(data)

    def test_optional_fields_in_carriers_and_nested_rows(self):
        for name, anchor in (
            (FILES[0], b'struct Message: Identifiable, Codable, Equatable {'),
            (FILES[1], b'struct ToolResultMessage: Codable {'),
            (self.delivery, b'struct RoomDelivery: Codable, Equatable {'),
            (self.rows, b'struct ID: Hashable, Codable {'),
            (self.rows, b'struct Member: Codable, Equatable {'),
            (self.rows, b'struct Message: Codable, Equatable, Identifiable {'),
        ):
            with self.subTest(anchor=anchor):
                data = self.sources[name]
                self.assertEqual(data.count(anchor), 1)
                path = self.tree / name
                path.write_bytes(data.replace(anchor, anchor + b'\n        var silentOptional: String? = nil', 1))
                with self.assertRaisesRegex(RuntimeError, 'nil fields count'):
                    verify(self.tree)
                path.write_bytes(data)


class WatchersPersistenceTests(unittest.TestCase):
    """The current tree: the reviewed ToolModels.swift change on top of the room contract."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.tree = Path(folder.name)
        self.sources = {name: (ROOT / name).read_bytes() for name in FILES + list(REGIONS) + contract.ROOM_FILES}
        for name, data in self.sources.items():
            dest = self.tree / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(data)
        self.path = self.tree / FILES[1]
        self.candidate = self.sources[FILES[1]]

    def refused(self, message='nil fields count'):
        with self.assertRaisesRegex(RuntimeError, message):
            verify(self.tree)

    def test_exact_chain_without_git(self):
        import hashlib
        from manage_reminders_migration import reverse_swift
        from bash_waits_migration import reverse_swift as reverse_waits
        from log_text_migration import reverse_swift as reverse_log
        watchers = json.loads(contract.WATCHERS_MANIFEST.read_text())
        self.assertEqual(watchers['sha256'], {FILES[1]: hashlib.sha256(self.candidate).hexdigest()})
        with patch('subprocess.Popen', side_effect=AssertionError('verify must work without Git')):
            verify(self.tree)
        self.assertEqual(self.path.read_bytes(), self.candidate)
        room = reverse_swift(reverse_waits(reverse_log(self.candidate)))
        self.assertEqual(hashlib.sha256(room).hexdigest(), contract._TOOL_MODELS_ROOM)
        self.path.write_bytes(room)
        with patch.object(contract, 'WATCHERS_MANIFEST', self.tree / 'absent.json'):
            verify(self.tree)   # the previous version still passes on its own

    def test_every_file_and_declaration_rejects_one_byte_or_field(self):
        for name, data in self.sources.items():
            with self.subTest(name=name):
                offset = len(data)
                if name in REGIONS:
                    anchor = (START_I if name == cmp.MAIN else REGIONS[name][0]).encode()
                    self.assertEqual(data.count(anchor), 1)
                    offset = data.index(anchor) + len(anchor)
                path = self.tree / name
                path.write_bytes(data[:offset] + b' ' + data[offset:])
                self.refused()
                path.write_bytes(data)
        anchor = b'struct ToolResultMessage: Codable {'
        self.path.write_bytes(self.candidate.replace(anchor, anchor + b'\n    var silentOptional: String? = nil', 1))
        self.refused()

    def test_every_manifest_is_required(self):
        for slot in ('WATCHERS_MANIFEST', 'ROOM_MANIFEST', 'GPT_PATCH_MANIFEST'):
            reference = json.loads(getattr(contract, slot).read_text())
            alternate = self.tree / 'alternate.json'
            alternate.unlink(missing_ok=True)
            with patch.object(contract, slot, alternate):
                self.refused()
                for text in ('{', 'null', '[]', '{}', json.dumps({**reference, 'source': 'wrong'}),
                             json.dumps({**reference, 'sha256': {**reference['sha256'], 'unexpected': '0' * 64}}),
                             json.dumps({**reference, 'sha256': {**reference['sha256'], FILES[1]: '0' * 64}})):
                    with self.subTest(slot=slot, text=text[:20]):
                        if slot == 'GPT_PATCH_MANIFEST' and text in ('{', 'null', '[]'):
                            continue   # that reader's own error, covered above by RoomPersistenceTests
                        alternate.write_text(text)
                        self.refused()

    def test_the_reviewed_hunks_restore_exactly_the_room_file(self):
        import manage_reminders_migration as migration
        before, after = migration.SWIFT[0]
        with patch.object(migration, 'SWIFT', [(before + b' ', after)] + migration.SWIFT[1:]):
            self.refused('did not restore')
        with patch.object(migration, 'SWIFT', migration.SWIFT[1:]):
            self.refused('did not restore')
        for wrong in ((before, b''), (before, after + b'?')):
            with patch.object(migration, 'SWIFT', [wrong]):
                self.refused('Invalid manage_reminders migration')

    def test_the_log_line_is_undone_exactly_once(self):
        import log_text_migration as migration
        old = migration.reverse_swift(self.candidate)
        self.assertEqual(old.replace(migration.BEFORE, migration.AFTER), self.candidate)
        for source in (old, self.candidate + migration.AFTER, self.candidate + migration.BEFORE):
            with self.assertRaisesRegex(RuntimeError, 'Invalid log text migration'):
                migration.reverse_swift(source)
        with patch.object(migration, 'BEFORE', migration.BEFORE + b' '):
            self.refused('did not restore')


if __name__ == '__main__': unittest.main()
