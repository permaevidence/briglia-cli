"""How the phone planted-bug scripts judge one mutant run (stage S10, Codex
round 1, R5). Shared by phone_channel_break_test.py, phonelink_break_test.py
and phone_transport_break_test.py.

A run is judged on its output:

- **inconclusive**: a `✖ SETUP-` line is in it. A setup guard failed: a fake
  host, relay, server or listener did not start, a child process was not
  spawned, a scratch directory or a fixture file was not there. Such a
  failure says nothing about the product, so the run proves nothing either
  way, whatever else failed. The caller runs it once more; inconclusive
  twice counts against the suite, as a miss does.
- **missed**: the run ended 0, or no line names the witness. A line names
  the witness only when it starts with `✖ <check> ` (with the space:
  `✖ CH10 …` does not name `CH1`) or is nothing but `✖ <check>`, as from a
  check that prints no detail.
- **precondition**: caught, but every line naming the witness is a product
  precondition guard of the selftests (`log.check("<check> <text>", false)`
  with literal text: a phone could not be paired, a code not made, …): the
  product changed and the suite noticed, before the assertion itself. Kept
  as a detection, and counted apart.
- **assertion**: caught on the witness's own assertion.

The precondition lines are read from the selftest sources. That list is used
for the count only, never to decide caught or not caught: a guard whose text
is built at run time is not in it, and is then counted as an assertion.
"""
import re
from pathlib import Path

SETUP = "✖ SETUP-"
GUARD = re.compile(r'(?:log\.check|check|log\.add|record)\("([A-Za-z]+[0-9]+[a-z]?) ([^"\\]*)"\s*,\s*false\s*\)')


def precondition_lines(root, patterns):
    """`✖ <id> <text>` for every literal guard of the selftests."""
    found = set()
    for pattern in patterns:
        for path in sorted(Path(root).glob(pattern)):
            for match in GUARD.finditer(path.read_text(encoding="utf-8")):
                found.add("✖ " + match.group(1) + " " + match.group(2))
    return found


def _is_precondition(line, preconditions):
    for known in preconditions:
        if line == known or line.startswith(known + " —") or line.startswith(known + " "):
            return True
    return False


def judge(output, returncode, check, preconditions):
    lines = output.splitlines()
    if any(line.startswith(SETUP) for line in lines):
        return "inconclusive"
    named = [line for line in lines if line == "✖ " + check or line.startswith("✖ " + check + " ")]
    if returncode == 0 or not named:
        return "missed"
    if all(_is_precondition(line, preconditions) for line in named):
        return "precondition"
    return "assertion"


def selftest():
    """Negative controls for `judge`: (name, passed)."""
    pre = {"✖ FC1 a second phone paired", "✖ RL1 a phone paired"}
    cases = [
        ("a setup failure with a line that names the witness is inconclusive",
         judge("✖ SETUP-FB6 the fake host started\n✖ FB6 resolved-address check\n", 1, "FB6", pre), "inconclusive"),
        ("a setup failure alone is inconclusive, never caught",
         judge("✖ SETUP-HOST a fake blob host started\n", 1, "FN1", pre), "inconclusive"),
        ("a `✖ CH10` line does not name the witness CH1",
         judge("✖ CH10 another check — detail\n", 1, "CH1", pre), "missed"),
        ("a `✖ CH1 ` line names the witness CH1",
         judge("✖ CH1 the check — detail\n", 1, "CH1", pre), "assertion"),
        ("a line that is nothing but the witness names it",
         judge("✖ a whole sentence\n", 1, "a whole sentence", pre), "assertion"),
        ("a longer sentence doesn't name a witness that ends within a word",
         judge("✖ a whole sentences\n", 1, "a whole sentence", pre), "missed"),
        ("caught only on a precondition line is counted as such",
         judge("✖ FC1 a second phone paired\n", 1, "FC1", pre), "precondition"),
        ("a precondition line next to the witness's assertion counts as an assertion",
         judge("✖ RL1 a phone paired\n✖ RL1 pairing counts as use — x\n", 1, "RL1", pre), "assertion"),
        ("a run that ended 0 is a miss, whatever it printed",
         judge("✖ CH1 the check\n", 0, "CH1", pre), "missed"),
        ("no line names the witness: a miss",
         judge("✖ CH2 other\n", 1, "CH1", pre), "missed"),
    ]
    return [(name, got == want) for name, got, want in cases]


def report(executed, failures, kinds):
    """The closing lines every script prints (the first is what the chain reads)."""
    print(f"\n{executed - failures}/{executed} deliberate breaks caught", flush=True)
    print(f"  caught on an assertion: {kinds.get('assertion', 0)}; caught only on a precondition line: {kinds.get('precondition', 0)}; "
          f"inconclusive twice (counted as not caught): {kinds.get('inconclusive', 0)}", flush=True)


def run_matcher_selftest():
    results = selftest()
    for name, passed in results:
        print(("✔ " if passed else "✖ ") + name)
    good = sum(1 for _, passed in results if passed)
    print(f"MATCHER-SELFTEST {good}/{len(results)}")
    return 0 if good == len(results) else 1
