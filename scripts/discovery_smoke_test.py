"""Offline controls for discovery suite selection and coverage reporting."""
import io
import os
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

import discovery_test
import smoke_test


NATIVE = "discovery native rows=2\n"
ALL = NATIVE + "discovery ripgrep rows=2\ndiscovery reader rows=3\ndiscovery automatic rows=4\n"
TOTAL = "discovery checks=20 failures=0\n"


class DiscoverySmokeTests(unittest.TestCase):
    def smoke(self, pin, stdout, status=0):
        env = {} if pin is None else {"DISCOVERY_TEST_RG": pin}
        result = subprocess.CompletedProcess([], status, stdout, "")
        with patch.dict(os.environ, env, clear=True), patch("sys.stdout", new_callable=io.StringIO) as log, \
                patch.object(smoke_test, "run_selftest", return_value=result) as run, \
                patch.object(smoke_test, "check") as check:
            smoke_test._section_discovery()
        run.assert_called_once()
        argv = run.call_args.args[0]
        self.assertEqual(Path(argv[1]).name, "discovery_test.py")
        self.assertEqual(argv[3:], ["--engine", "all" if pin else "native"])
        self.assertEqual(check.call_count, 2)
        return [call.args[1] for call in check.call_args_list], log.getvalue() + check.call_args.args[0]

    def test_offline_runs_native_and_discloses_remaining_suites(self):
        checks, report = self.smoke(None, NATIVE + TOTAL)
        self.assertEqual(checks, [True, True])
        self.assertIn("native (2 rows)", report)
        self.assertIn("DISCOVERY_TEST_RG", report)
        self.assertIn("required for ripgrep, reader and automatic", report)
        self.assertIn(False, self.smoke(None, TOTAL)[0])
        self.assertIn(False, self.smoke(None, NATIVE)[0])
        self.assertIn(False, self.smoke(None, NATIVE + "discovery checks=0 failures=0\n")[0])
        self.assertIn(False, self.smoke(None, NATIVE + "discovery checks=1 failures=1\n")[0])

    def test_provisioned_requires_all_four_and_never_retries(self):
        checks, report = self.smoke("/fixture/rg", ALL + TOTAL)
        self.assertEqual(checks, [True, True])
        for mode in ("native", "ripgrep", "reader", "automatic"):
            self.assertIn(mode, report)
        for incomplete in (NATIVE, ALL + NATIVE, ALL.replace("reader rows=3", "reader rows=0")):
            self.assertIn(False, self.smoke("/fixture/rg", incomplete + TOTAL)[0])
        self.assertIn(False, self.smoke("relative", "", status=1)[0])
        self.assertIn(False, self.smoke("/fixture/rg", ALL + TOTAL, status=1)[0])

    def test_direct_driver_still_defaults_to_all_without_a_pin(self):
        with patch.dict(os.environ, {}, clear=True), patch.object(sys, "argv", ["discovery_test.py", "cli"]), \
                patch.object(discovery_test, "run", return_value=False) as run:
            self.assertEqual(discovery_test.main(), 1)
            run.assert_called_once_with(Path("cli"), "all", None)

    def test_driver_rejects_missing_or_relative_pin_before_launch(self):
        for env in ({}, {"DISCOVERY_TEST_RG": "rg"}):
            with patch.dict(os.environ, env, clear=True), patch.object(subprocess, "Popen") as launch, \
                    patch.object(discovery_test.shutil, "copyfile"), patch.object(Path, "chmod"):
                with self.assertRaisesRegex(SystemExit, "DISCOVERY_TEST_RG must be an absolute path"):
                    discovery_test.run(Path("cli"), "all", None)
                launch.assert_not_called()


if __name__ == "__main__":
    unittest.main(testRunner=unittest.TextTestRunner(stream=sys.stdout))
