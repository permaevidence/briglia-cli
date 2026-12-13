"""Offline controls for the P61 witness. No builds, mutations or processes."""
import unittest
from unittest.mock import Mock

import packs_break_test as runner


class WorkerRecoveryTests(unittest.TestCase):
    witness = next(m[2] for m in runner.MUTATIONS if m[0] == "P61")
    setup = (1, "✖ SETUP-TB88 leader and child were not ready\n")
    assertion = (1, "✖ TB88 recovery: leader exited after SIGTERM — exitedOnTerm=true alive=false\n")

    def test_two_inconclusive_attempts_miss(self):
        run = Mock(side_effect=[self.setup, self.setup, self.assertion])
        detected, verdict, _ = runner.judge_attempts(run, self.witness, set())
        self.assertEqual((detected, verdict, run.call_count), (False, "inconclusive", 2))

    def test_recovery_assertion_catches_p61_on_retry(self):
        run = Mock(side_effect=[self.setup, self.assertion])
        detected, verdict, _ = runner.judge_attempts(run, self.witness, set())
        self.assertEqual((detected, verdict, run.call_count), (True, "assertion", 2))


if __name__ == "__main__":
    unittest.main()
