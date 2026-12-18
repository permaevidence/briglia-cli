"""Run the discovery contract in an isolated CLI process.

Set DISCOVERY_TEST_RG to the pinned platform executable. Pass --engine native
to run without it. --stress all runs three separate fixed-cap searches, even
if the first fails, so a baseline captures each process's memory peak.
"""

import argparse
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile


CASES = Path(__file__).resolve().parent / "fixtures" / "discovery-contract" / "cases.json"


def run(binary, engine, stress):
    with tempfile.TemporaryDirectory(prefix="discovery-run-") as home:
        root = Path(home)
        # Keep preference domains and all launcher re-entry private as well.
        cli = root / root.name
        shutil.copyfile(binary, cli)
        cli.chmod(0o700)
        env = {
            "HOME": home,
            "XDG_CONFIG_HOME": str(root / "config"),
            "XDG_DATA_HOME": str(root / "data"),
            "BRIGLIA_RELEASE_TRUST_FILE": str(root / "trust"),
            "BRIGLIA_TEST_SPILL_ROOT": home,
            "TMPDIR": home,
            "PATH": "/usr/bin:/bin",
        }
        if engine != "native":
            rg = os.environ.get("DISCOVERY_TEST_RG", "")
            if not os.path.isabs(rg):
                sys.exit("DISCOVERY_TEST_RG must be an absolute path to the pinned rg")
            env["DISCOVERY_TEST_RG"] = rg
        args = [str(cli), "__discovery-selftest", "--cases", str(CASES), "--engine", engine]
        if stress:
            args.extend(["--stress", stress])
        with subprocess.Popen(args, cwd=home, env=env, start_new_session=True) as proc:
            try:
                status = proc.wait(timeout=240)
            except subprocess.TimeoutExpired:
                print("discovery timed out", file=sys.stderr)
                return False
            finally:
                if proc.poll() is None:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait()
        return status == 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--engine", choices=["all", "native", "ripgrep", "reader", "automatic"])
    parser.add_argument("--stress", choices=["1", "10", "100", "all"])
    args = parser.parse_args()
    engine = args.engine or ("ripgrep" if args.stress else "all")
    if args.stress and engine not in ("native", "ripgrep"):
        parser.error("--stress needs one engine, native or ripgrep")
    sizes = ["1", "10", "100"] if args.stress == "all" else [args.stress]
    outcomes = [run(args.binary, engine, size) for size in sizes]
    return 0 if all(outcomes) else 1


if __name__ == "__main__":
    sys.exit(main())
