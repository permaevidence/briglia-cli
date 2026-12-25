"""Offline Linux verifier checks. Run with python3 scripts/installer_linux_verifier_test.py."""

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


INSTALLER = Path(__file__).resolve().with_name("get-briglia.sh")

# The installer also tries absolute Homebrew paths outside PATH. Hide those
# tools during discovery, including when running this Linux test on a Mac.
SHELL = r'''
command() {
    if [[ "$1" == -v && "$2" == /*/openssl ]]; then return 1; fi
    builtin command "$@"
}
source "$1"
'''


class LinuxVerifierTest(unittest.TestCase):
    def attempt(self, flag, python="working", openssl="working"):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            tools, dest, log = root / "tools", root / "dest", root / "events"
            tools.mkdir()
            log.touch()

            def stub(name, body):
                path = tools / name
                path.write_text("#!/bin/bash\n" + body + "\n")
                path.chmod(0o700)

            for name in ("mktemp", "mkdir", "rm"):
                (tools / name).symlink_to(shutil.which(name))
            stub("uname", 'case "$1" in -s) echo Linux;; -m) echo x86_64;; *) exit 1;; esac')
            for name in ("curl", "wget", "tar", "install", "cp", "sudo"):
                stub(name, 'echo "${0##*/} ${!#}" >> "$LOG"\nexit 81')
            if python != "missing":
                action = 'exec "$PYTHON" -ISB "$@"' if python == "working" else "exit 2"
                stub("python3", 'echo python3 >> "$LOG"\n' + action)
            if openssl != "missing":
                # Model the local capability probe only. No release is ever served.
                stub("openssl", r'''
                    echo "$1" >> "$LOG"
                    case "$1" in
                        pkey) exit 0 ;;
                        pkeyutl)
                            [[ "$MODE" != broken ]] || exit 1
                            [[ "$MODE" == accepts_all || "${!#}" == */probe/sig ]] ;;
                        *) exit 2 ;;
                    esac
                ''')
            env = dict(PATH=str(tools), HOME=str(root), TMPDIR=str(root), LOG=str(log),
                       MODE=openssl, PYTHON=sys.executable, BRIGLIA_INSTALL_DIR=str(dest),
                       BRIGLIA_RELEASE_BASE="https://offline.invalid/releases")
            if flag is not None:
                env["BRIGLIA_SIGNED_ONLY"] = flag
            result = subprocess.run(["/bin/bash", "-c", SHELL, "installer", str(INSTALLER)],
                                    cwd=root, env=env, capture_output=True, text=True, timeout=15)
            self.assertFalse(dest.exists(), "installer reached placement")
            return result, log.read_text().splitlines()

    def test_refusal_before_any_fetch(self):
        cases = [
            ("missing", "working", []),
            ("broken", "working", ["python3"]),
            ("working", "missing", []),
            ("working", "broken", ["python3", "pkey", "pkeyutl"]),
            ("working", "accepts_all", ["python3", "pkey", "pkeyutl", "pkeyutl"]),
        ]
        for flag in (None, "0", "1"):
            for python, openssl, expected in cases:
                with self.subTest(flag=flag, python=python, openssl=openssl):
                    result, events = self.attempt(flag, python, openssl)
                    self.assertEqual(events, expected, result)
                    self.assertEqual(result.returncode, 1, result)
                    self.assertNotIn("TLS only", result.stdout)
                    if flag == "1":
                        self.assertIn("BRIGLIA_SIGNED_ONLY=1", result.stdout)
                        self.assertIn("nothing was downloaded or installed", result.stdout)
                    else:
                        self.assertIn("lacks python3 or an Ed25519-capable openssl", result.stdout)
                        self.assertIn("Refusing to download or install", result.stdout)
                        self.assertIn("Install Python 3 and OpenSSL 3 with Ed25519", result.stdout)

    def test_working_probe_requests_signed_metadata_first(self):
        for flag in (None, "0", "1"):
            with self.subTest(flag=flag):
                result, events = self.attempt(flag)
                self.assertEqual(events, ["python3", "pkey", "pkeyutl", "pkeyutl",
                                          "curl https://offline.invalid/releases/latest/download/manifest.sig.json"], result)
                self.assertEqual(result.returncode, 81, result)  # stopped by the fetch stub


if __name__ == "__main__":
    unittest.main()
