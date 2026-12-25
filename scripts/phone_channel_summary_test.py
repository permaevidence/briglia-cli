"""Offline synthetic transcripts for the phone-channel smoke parser."""

import ast
from pathlib import Path
import re
import unittest


SCRIPTS = Path(__file__).resolve().parent
ENROLL = "manager-enrollment"
DISCOVER = "host-discovery"
ADMISSION = "host-picker-admission"
DISPATCH = "host-picker-dispatch"
CHANGES = "phone-assistant-changes"
SWITCH = "manager-phoneswitch"
TAIL = [
    "manager-exec-restart", "manager-exec-upgrade", "manager-exec-coordinated",
    "manager-exec-ordinary", "manager-exec-progress-solo", "manager-exec-progress-coordinated",
    "manager-exec-progress-managed", "manager-exec-progress-revoked", "off",
]


def load_validator():
    # Importing smoke_test would also read the environment and release source.
    # Load only the pure function, without initializing the smoke runner.
    source = (SCRIPTS / "smoke_test.py").read_text(encoding="utf-8")
    name = "_phone_channel_batch_error"
    function, = [node for node in ast.parse(source).body
                 if isinstance(node, ast.FunctionDef) and node.name == name]
    namespace = {"re": re}
    exec(ast.get_source_segment(source, function), namespace)
    return namespace[name]


def ordinary_groups():
    source = (SCRIPTS.parent / "TelegramConcierge/CLI/PhoneChannelSelftest.swift").read_text(encoding="utf-8")
    # managerGroups appends execGroups outside its literal. Those belong to tail.
    groups = []
    for name in ("hostGroups", "managerGroups"):
        literal, = re.findall(rf"static let {name} = (\[[^]]*\])", source)
        groups.extend(ast.literal_eval(re.sub(r"//.*", "", literal)))
    groups.remove(DISCOVER)
    groups.remove(ENROLL)
    groups.remove(DISPATCH)
    groups.remove(CHANGES)
    return groups


def header(name):
    return f"— {name}\n"


def guard(name):
    return (f"✔ NG {name}: no blob request left loopback (the network guard refused none) "
            "and no phone link with the production configuration was made in this process\n")


def summary(count):
    return f"\nAll {count} phone channel checks passed\n"


class PhoneChannelSummaryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.validate = staticmethod(load_validator())
        cls.groups = ordinary_groups()
        cls.ordinary = "".join(header(name) + guard(name) for name in cls.groups) + summary(len(cls.groups))
        child = (header(ENROLL) + "✔ ME extra accepted the inherited message once\n"
                 + guard(ENROLL) + summary(2))
        completed = "✔ ME extra owner completed\n"
        cls.enrollment = header(ENROLL) + child + completed + guard(ENROLL) + summary(2)
        cls.discovery = (header(DISCOVER) + "✔ HD1 a standalone extra keeps legacy access only\n"
                         + child + completed + guard(DISCOVER) + summary(3))
        cls.dispatch = header(DISPATCH) + guard(DISPATCH) + summary(1)
        cls.changes_child = header(CHANGES) + guard(CHANGES) + summary(30)
        cls.switch = header(SWITCH) + guard(SWITCH) + summary(1)
        # Keep the original seven-summary input for every historical mutation.
        cls.main = cls.ordinary + cls.enrollment + cls.discovery + cls.dispatch + cls.switch
        cls.updated_main = cls.with_changes(cls.main)
        cls.tail = "".join(header(name) + guard(name) + summary(1) for name in TAIL)
        cls.batches = (("main", cls.updated_main), ("tail", cls.tail))
        cls.negative_batches = (("main", cls.main),) + cls.batches

    @classmethod
    def with_changes(cls, output):
        # Match only the header so mutations inside the switch child survive.
        return output.replace(header(SWITCH), cls.changes_child + header(SWITCH), 1)

    def assert_rejected_at_eight(self, output):
        self.assertEqual(output.count("phone channel checks passed"), 8)
        self.assertIsNotNone(self.validate("main", 0, output, ""))

    def assert_rejected_with_changes(self, output):
        # The missing child alone rejects the old input. Exercise the original
        # defect again with all eight summary boundaries present.
        self.assertEqual(output.count("phone channel checks passed"), 7)
        self.assertIsNotNone(self.validate("main", 0, output, ""))
        self.assert_rejected_at_eight(self.with_changes(output))

    def test_registered_main_and_tail(self):
        self.assertEqual(self.tail.count("phone channel checks passed"), 9)
        for batch, output in self.batches:
            with self.subTest(batch=batch):
                self.assertIsNone(self.validate(batch, 0, output, ""))
                self.assertIsNone(self.validate(batch, 0, output, "unrelated diagnostic\n"))

    def test_seven_summary_main(self):
        output = self.main.replace(self.dispatch, header(DISPATCH) + guard(DISPATCH) + summary(22))
        self.assertEqual(output.count("phone channel checks passed"), 7)
        self.assertIsNotNone(self.validate("main", 0, output, ""))
        output = self.with_changes(output)
        self.assertEqual(output.count("phone channel checks passed"), 8)
        self.assertIsNone(self.validate("main", 0, output, ""))

    def test_picker_guards_and_repeated_groups(self):
        for name in (ADMISSION, DISPATCH):
            group = header(name) + guard(name)
            with self.subTest(name=name):
                self.assert_rejected_with_changes(self.main.replace(guard(name), ""))
                self.assert_rejected_with_changes(self.main.replace(group, group * 2))

    def test_admission_follows_writer_in_ordinary_run(self):
        writer = header("host-picker-writer") + guard("host-picker-writer")
        admission = header(ADMISSION) + guard(ADMISSION)
        self.assertIn(writer + admission, self.ordinary)
        for output in (
            self.main.replace(admission, ""),
            self.main.replace(writer + admission, admission + writer),
            self.main.replace(admission, "").replace(self.dispatch, admission + self.dispatch),
        ):
            self.assert_rejected_with_changes(output)

    def test_dispatch_requires_its_own_child_after_discovery(self):
        # Keep seven summaries even when a group moves across a child boundary.
        group = header(DISPATCH) + guard(DISPATCH)
        admission = header(ADMISSION) + guard(ADMISSION)
        misplaced = self.main.replace(self.dispatch, summary(1))
        swapped = self.discovery.replace(header(ENROLL), header(DISCOVER)).replace(
            header(DISCOVER), header(ENROLL), 1)
        for output in (
            self.main.replace(group, admission).replace(admission, group, 1),
            misplaced.replace(header("manager-inbound"), group + header("manager-inbound")),
            misplaced.replace(guard(DISCOVER), group + guard(DISCOVER)),
            misplaced.replace(header(SWITCH), header(SWITCH) + group),
            self.ordinary + self.discovery + self.enrollment + self.dispatch + self.switch,
            self.ordinary + self.enrollment + swapped + self.dispatch + self.switch,
            self.ordinary + self.enrollment + self.dispatch + self.discovery + self.switch,
            self.ordinary + self.enrollment + self.switch + self.discovery + self.dispatch,
            self.ordinary + self.enrollment + self.discovery + self.switch + self.dispatch,
        ):
            self.assert_rejected_with_changes(output)

    def test_old_six_summary_main_and_dispatch_summary_count(self):
        old_groups = [name for name in self.groups if name != ADMISSION]
        old_ordinary = "".join(header(name) + guard(name) for name in old_groups) + summary(len(old_groups))
        old_main = old_ordinary + self.enrollment + self.discovery + self.switch
        self.assertEqual(old_main.count("phone channel checks passed"), 6)
        group = header(DISPATCH) + guard(DISPATCH)
        for output in (
            old_main,
            old_main.replace(header("manager-inbound"), group + header("manager-inbound")),
            self.main.replace(self.dispatch, ""),
            self.main.replace(self.dispatch, group),
            self.main.replace(self.dispatch, self.dispatch + summary(1)),
            self.main.replace(self.dispatch, self.dispatch * 2),
        ):
            self.assertIsNotNone(self.validate("main", 0, output, ""))
            self.assertIsNotNone(self.validate("main", 0, self.with_changes(output), ""))

        # Restore the dispatch slot independently of admission. Also keep
        # eight summaries when dispatch is empty, misplaced or repeated.
        empty_dispatch = self.updated_main.replace(self.dispatch, summary(1))
        for output in (
            self.with_changes(old_main.replace(self.switch, self.dispatch + self.switch)),
            empty_dispatch,
            empty_dispatch.replace(header("manager-inbound"), group + header("manager-inbound")),
            self.updated_main.replace(self.dispatch, summary(1) + group),
            self.updated_main.replace(self.dispatch, group * 2 + summary(1)),
        ):
            self.assert_rejected_at_eight(output)

    def test_assistant_changes_is_an_independent_child(self):
        self.assertNotIn(CHANGES, self.groups)
        self.assertEqual(self.updated_main, self.ordinary + self.enrollment + self.discovery
                         + self.dispatch + self.changes_child + self.switch)
        self.assertEqual(self.updated_main.count("phone channel checks passed"), 8)
        self.assertIsNone(self.validate("main", 0, self.updated_main, ""))

    def test_prior_main_without_assistant_changes(self):
        self.assertEqual(self.main.count("phone channel checks passed"), 7)
        self.assertIsNotNone(self.validate("main", 0, self.main, ""))
        self.assertIsNotNone(self.validate("main", 0, self.main, "unrelated diagnostic\n"))

    def test_assistant_changes_cannot_be_omitted_or_duplicated(self):
        group = header(CHANGES) + guard(CHANGES)
        for copies in (0, 2):
            with self.subTest(copies=copies):
                output = self.updated_main.replace(self.changes_child, self.changes_child * copies)
                self.assertEqual(output.count("phone channel checks passed"), 7 + copies)
                self.assertIsNotNone(self.validate("main", 0, output, ""))
                self.assert_rejected_at_eight(self.updated_main.replace(group, group * copies))

    def test_assistant_changes_requires_its_own_guard(self):
        for replacement in ("", guard(ADMISSION), guard(DISPATCH), guard(SWITCH),
                            f"✔ NG {CHANGES}: no blob request left loopback\n"):
            with self.subTest(replacement=replacement):
                self.assert_rejected_at_eight(self.updated_main.replace(guard(CHANGES), replacement))

    def test_assistant_changes_requires_its_own_summary(self):
        group = header(CHANGES) + guard(CHANGES)
        missing = self.updated_main.replace(self.changes_child, group)
        self.assertEqual(missing.count("phone channel checks passed"), 7)
        self.assertIsNotNone(self.validate("main", 0, missing, ""))
        for neighbor in (self.dispatch, self.switch):
            with self.subTest(neighbor=neighbor):
                self.assert_rejected_at_eight(missing.replace(neighbor, neighbor + summary(30)))

    def test_assistant_changes_cannot_move_across_child_boundaries(self):
        group = header(CHANGES) + guard(CHANGES)
        misplaced = self.updated_main.replace(group, "")
        for name in (ADMISSION, ENROLL, DISCOVER, DISPATCH, SWITCH):
            with self.subTest(name=name):
                output = misplaced.replace(guard(name), group + guard(name), 1)
                self.assert_rejected_at_eight(output)

    def test_assistant_changes_cannot_swap_with_either_neighbor(self):
        for first, second in ((self.dispatch, self.changes_child), (self.changes_child, self.switch)):
            with self.subTest(first=first):
                self.assert_rejected_at_eight(self.updated_main.replace(first + second, second + first))

    def test_ordinary_requires_each_registered_group_and_guard(self):
        for name in self.groups:
            with self.subTest(name=name):
                group = header(name) + guard(name)
                self.assert_rejected_with_changes(self.main.replace(group, ""))
                shortened = self.main.replace(guard(name), f"✔ NG {name}:\n")
                self.assert_rejected_with_changes(shortened)
        first, second = [header(name) + guard(name) for name in self.groups[:2]]
        reordered = self.main.replace(first + second, second + first)
        self.assert_rejected_with_changes(reordered)
        for name in [SWITCH, ENROLL, DISCOVER, *TAIL]:
            with self.subTest(intruder=name):
                self.assertIsNotNone(self.validate("main", 0, header(name) + guard(name) + self.main, ""))
                self.assert_rejected_at_eight(header(name) + guard(name) + self.updated_main)

    def test_headers_guards_and_summary_positions(self):
        for batch, output in self.negative_batches:
            no_summaries = re.sub(r"^All .*\n", "", output, flags=re.M)
            self.assertIsNotNone(self.validate(batch, 0, no_summaries, ""))
            for match in re.finditer(r"^(?:— |✔ NG |All ).*\n", output, re.M):
                line = match.group()
                before, after = output[:match.start()], output[match.end():]
                with self.subTest(batch=batch, line=line, offset=match.start()):
                    for replacement in ("", line + line, line.rstrip("\n") + " extra\n"):
                        self.assertIsNotNone(self.validate(batch, 0, before + replacement + after, ""))
                    self.assertIsNotNone(self.validate(batch, 0, before + after, line))
                    if line.startswith("All "):
                        self.assertIsNotNone(self.validate(batch, 0, before + line[:10], ""))
                        self.assertIsNotNone(self.validate(batch, 0, before + summary(0) + after, ""))

    def test_nested_order_and_old_main(self):
        old = self.ordinary + self.switch
        swapped = self.discovery.replace(header(ENROLL), header(DISCOVER)).replace(
            header(DISCOVER), header(ENROLL), 1)
        # These inputs predate dispatch as well as the assistant changes. Restore
        # both children, keeping empty slots for any missing groups.
        end = self.dispatch + self.changes_child + self.switch
        for output in (old, self.enrollment + self.discovery + self.switch):
            self.assertIsNotNone(self.validate("main", 0, output, ""))
            self.assertIsNotNone(self.validate("main", 0, output.replace(self.switch, end), ""))
        self.assert_rejected_at_eight(self.ordinary + summary(1) * 4 + end)
        for output in (
            summary(1) + self.enrollment + self.discovery + self.switch,
            self.ordinary + self.discovery + self.enrollment + self.switch,
            self.ordinary + self.enrollment + self.switch + self.discovery,
            self.ordinary + self.enrollment + swapped + self.switch,
        ):
            self.assertIsNotNone(self.validate("main", 0, output, ""))
            self.assert_rejected_at_eight(output.replace(self.switch, end))
        for output in (
            self.main.replace(header(DISCOVER), header(ENROLL)),
            self.main.replace(header(ENROLL) * 2, header(ENROLL) + header(DISCOVER)),
            self.main.replace(guard(DISCOVER), guard(ENROLL)),
            self.main.replace(guard(ENROLL) + summary(2), summary(2) + guard(ENROLL), 1),
            self.main.replace(summary(2), summary(2) + header(ENROLL), 1),
            self.main.replace(header(ENROLL) * 2, header(ENROLL), 1).replace(
                summary(2), summary(2) + header(ENROLL), 1),
            self.main + header(SWITCH),
        ):
            self.assert_rejected_with_changes(output)

    def test_tail_order_and_final_off(self):
        first = header(TAIL[0]) + guard(TAIL[0]) + summary(1)
        for output in (self.tail[len(first):] + first, self.tail.replace("off", SWITCH),
                       self.tail[:-len(header("off") + guard("off") + summary(1))],
                       self.tail + header("off")):
            self.assertIsNotNone(self.validate("tail", 0, output, ""))

    def test_false_successes_and_failures_on_either_stream(self):
        for batch, output in self.negative_batches:
            for status in (1, -9):
                self.assertIsNotNone(self.validate(batch, status, output, ""))
            for bad in ("✖ failed check", "1 of 5 phone channel check(s) FAILED",
                        "All 0 phone channel checks passed", "All 01 phone channel checks passed",
                        "All 1 phone channel checks passed", "prefix All 1 phone channel checks passed",
                        "All 1 phone channel checks passed!", "All 1 phone channel checks pass"):
                with self.subTest(batch=batch, bad=bad):
                    self.assertIsNotNone(self.validate(batch, 0, output + bad + "\n", ""))
                    self.assertIsNotNone(self.validate(batch, 0, output, bad + "\n"))


if __name__ == "__main__":
    unittest.main()
