#!/usr/bin/env python3
"""Negative checks for the independent raw-byte comparison and instrumentation."""
import base64
import copy
import pathlib
import tempfile
import unittest
from chat_wire_baseline import compare, instrument, URL_FILE, URL_LITERAL, validate_refusals, validate_scratch_path


class ComparatorTests(unittest.TestCase):
    def setUp(self):
        self.reference = {"fixture": {"body_base64": base64.b64encode(b'{"role":"tool"}').decode(),
                          "target": "/v1/chat/completions", "headers": {"host": "127.0.0.1:<capture-port>",
                          "x-session-id": "fixed", "accept": "*/*"}, "scratch_path_substitutions": 1}}

    def test_rejects_mutations(self):
        for mutation in ("space", "role", "truncation", "missing", "extra", "target", "affinity", "accept", "new_header", "missing_header", "substitution"):
            with self.subTest(mutation=mutation):
                changed = copy.deepcopy(self.reference)
                item = changed["fixture"]
                if mutation in ("space", "role", "truncation"):
                    bodies = {"space": b'{ "role":"tool"}', "role": b'{"role":"user"}', "truncation": b'{"role":'}
                    item["body_base64"] = base64.b64encode(bodies[mutation]).decode()
                elif mutation == "missing": changed.clear()
                elif mutation == "extra": changed["extra"] = copy.deepcopy(item)
                elif mutation == "target": item["target"] = "/responses"
                elif mutation == "affinity": item["headers"]["x-session-id"] = "rotated"
                elif mutation == "accept": item["headers"]["accept"] = "application/json"
                elif mutation == "new_header": item["headers"]["unexpected"] = "yes"
                elif mutation == "missing_header": del item["headers"]["accept"]
                else: item["scratch_path_substitutions"] = 0
                with self.assertRaises(RuntimeError): compare(self.reference, changed)

    def test_native_home_is_independent_of_python_home(self):
        native = "/synthetic-native-home/Documents/Briglia/scratch/repos"
        self.assertEqual(validate_scratch_path(native, native), native)
        for changed in ("/changed/Documents/Briglia/scratch/repos", "relative/Documents/Briglia/scratch/repos", native + "/changed"):
            with self.subTest(changed=changed), self.assertRaises(RuntimeError):
                validate_scratch_path(changed, native)
        with self.assertRaises(RuntimeError):
            validate_scratch_path("relative/Documents/Briglia/scratch/repos", "relative/Documents/Briglia/scratch/repos")

    def test_same_passes(self):
        compare(self.reference, copy.deepcopy(self.reference))

    def test_overlay_refuses_changed_production_anchor(self):
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            (root / "TelegramConcierge/CLI").mkdir(parents=True)
            (root / "TelegramConcierge/CLI/AdaMain.swift").write_text("AffinitySelftest.self,")
            (root / URL_FILE).parent.mkdir(parents=True)
            (root / URL_FILE).write_text(URL_LITERAL.replace("openrouter.ai", "example.com"))
            with self.assertRaisesRegex(RuntimeError, "URL anchor changed"):
                instrument(root)


class RefusalExceptionTests(unittest.TestCase):
    """Phone polish Part B, option A: only the reviewed fixture, only with nothing sent."""
    ok = {"fixture": "anthropic_claude-sonnet-4-12", "requests": "0",
          "error": "No AI provider is set up now (Please configure your OpenRouter API key)"}

    def test_the_reviewed_refusal_passes(self):
        self.assertEqual(validate_refusals([dict(self.ok)], allow=True), {"anthropic_claude-sonnet-4-12"})
        self.assertEqual(validate_refusals([], allow=False), set())

    def test_rejects_everything_else(self):
        cases = {
            "reference refuses": ([dict(self.ok)], False),
            "other fixture": ([dict(self.ok, fixture="anthropic_claude-sonnet-4-11")], True),
            "a request was sent": ([dict(self.ok, requests="1")], True),
            "another error": ([dict(self.ok, error="Incomplete capture")], True),
            "duplicate": ([dict(self.ok), dict(self.ok)], True),
        }
        for label, (refused, allow) in cases.items():
            with self.subTest(label), self.assertRaises(RuntimeError):
                validate_refusals(refused, allow=allow)


if __name__ == "__main__":
    # Include the grep, manage_reminders and bash wait controls in the existing wire comparator CI invocation.
    from grep_description_migration_test import GrepDescriptionMigrationTests
    from manage_reminders_migration_test import ManageRemindersMigrationTests
    from bash_waits_migration_test import BashWaitsMigrationTests
    unittest.main()
