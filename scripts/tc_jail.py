#!/usr/bin/env python3
"""Bare-machine jail for the private toolchain lab runs (plan v7.1 §11.1,
§25.3 item 10). Lab tool, not a product path, not a CI step yet.

macOS: `sandbox-exec` with a generated profile that
  - denies READING Homebrew, /usr/local, Google Chrome, LibreOffice, the
    Command Line Tools and the selected Xcode developer directory, so the run
    sees a Mac with nothing installed;
  - denies reading AND writing the live Briglia state (Bree's preferences,
    ~/.config/briglia, ~/.local/share/briglia, ~/.local/share/briglia-packs,
    the tester);
  - denies the network except loopback, using ONLY
    `network-outbound (remote ip "localhost:*")`, inbound/bind on
    `local ip "localhost:*"` and unix sockets (M0: a `local ip` allow on
    `network*` lets numeric-IP traffic out);
  - applies to the whole process tree.
Linux: `docker run --network none` with only the lab folder mounted.

Every `run` is preceded by a preflight that must PROVE the denial: numeric
IPv4 and IPv6 TCP and UDP to OFF-HOST targets (1.1.1.1 port 80 and a DNS
query to port 53; 2606:4700:4700::1111) fail inside the jail with EPERM (the
sandbox refused before any routing) while the same probes from outside
succeed. IPv6 is accepted on EPERM alone when this machine has no IPv6 route;
that stays a recorded gap (plan §25.4 item 10), not a full proof. NOTE: the
profile's `remote ip "localhost:*"` also admits this machine's OWN interface
addresses (LAN IPv4, link-local IPv6): such traffic stays on this machine,
but an on-host canary can never prove denial, and a jailed run can reach
services this Mac exposes on those addresses (recorded in the evidence);
a read-denied and a write-denied decoy are refused inside and usable
outside; a child process is covered. Without that proof the harness refuses
to run anything. The jailed command gets a private binary name
(`briglia-tc-lab`, so a private preferences domain), temporary HOME, XDG_*
and TMPDIR, a minimal PATH, no BRIGLIA_/ADA_/SM_ variables except
BRIGLIA_PACK_TEST_* given with --env, and the fake provider/upstream
addresses (loopback only), without which it refuses to start.

Usage:
  tc_jail.py profile
  tc_jail.py preflight [--evidence FILE]
  tc_jail.py run --binary PATH --fake-provider URL --fake-upstream URL
                 [--env KEY=VAL ...] [--keep] [--evidence FILE] -- ARGS...
  tc_jail.py run --linux --image IMAGE --binary PATH --fake-provider URL
                 --fake-upstream URL -- ARGS...
"""
import argparse
import json
import os
import platform
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import urlparse

HOME = os.path.expanduser("~")
LIVE_PATHS = [
    ("literal", f"{HOME}/Library/Preferences/briglia.plist"),
    ("subpath", f"{HOME}/.config/briglia"),
    ("subpath", f"{HOME}/.local/share/briglia"),
    ("subpath", f"{HOME}/.local/share/briglia-packs"),
    ("subpath", f"{HOME}/.local/briglia-tester"),
]
PERL = "/usr/bin/perl"
CANARY_V4 = "1.1.1.1"
CANARY_V6 = "2606:4700:4700::1111"
LAB_NAME = "briglia-tc-lab"


def xcode_developer_dir():
    """The selected developer directory, read from the link (never by
    running xcode-select, R8)."""
    try:
        target = os.readlink("/var/db/xcode_select_link")
    except OSError:
        return None
    m = re.match(r"^(/Applications/[^/]+\.app)/", target + "/")
    return m.group(1) if m else target


def read_denied_paths():
    paths = ["/opt/homebrew", "/usr/local", "/Applications/Google Chrome.app",
             "/Applications/LibreOffice.app", "/Library/Developer/CommandLineTools"]
    dev = xcode_developer_dir()
    if dev and dev not in paths:
        paths.append(dev)
    return paths


def sb_quote(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def make_profile(decoy_read=None, decoy_write=None):
    lines = [
        "(version 1)",
        "(allow default)",
        "(deny network*)",
        '(allow network-outbound (remote ip "localhost:*"))',
        '(allow network-inbound (local ip "localhost:*"))',
        '(allow network-bind (local ip "localhost:*"))',
        "(allow network* (local unix-socket))",
        "(allow network* (remote unix-socket))",
        "(deny file-read* " + " ".join(f"(subpath {sb_quote(p)})" for p in read_denied_paths()) + ")",
    ]
    live = " ".join(f"({kind} {sb_quote(p)})" for kind, p in LIVE_PATHS)
    lines.append(f"(deny file-read* file-write* {live})")
    if decoy_read:
        lines.append(f"(deny file-read* (literal {sb_quote(decoy_read)}))")
    if decoy_write:
        lines.append(f"(deny file-write* (subpath {sb_quote(decoy_write)}))")
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------- canary

def local_addresses():
    """First non-loopback IPv4 and IPv6 address of this machine (macOS ifconfig)."""
    out = subprocess.run(["/sbin/ifconfig"], capture_output=True, text=True).stdout
    v4 = v6 = None
    iface = None
    for line in out.splitlines():
        if line and not line[0].isspace():
            iface = line.split(":", 1)[0]
            continue
        s = line.strip().split()
        if len(s) >= 2 and s[0] == "inet" and not s[1].startswith("127.") and v4 is None:
            v4 = s[1]
        if len(s) >= 2 and s[0] == "inet6" and iface and not iface.startswith(("lo", "utun", "awdl", "llw")) and v6 is None:
            v6 = s[1] if "%" in s[1] else (f"{s[1]}%{iface}" if s[1].startswith("fe80") else s[1])
    return v4, v6


class Canary:
    """TCP + UDP listeners on one address; records the tag each client sends."""

    def __init__(self, addr):
        self.addr = addr
        self.seen = []
        fam = socket.AF_INET6 if ":" in addr else socket.AF_INET
        info = socket.getaddrinfo(addr, 0, fam, socket.SOCK_STREAM)[0][4]
        self.tcp = socket.socket(fam, socket.SOCK_STREAM)
        self.tcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.tcp.bind(info)
        self.tcp.listen(16)
        self.tcp_port = self.tcp.getsockname()[1]
        uinfo = socket.getaddrinfo(addr, 0, fam, socket.SOCK_DGRAM)[0][4]
        self.udp = socket.socket(fam, socket.SOCK_DGRAM)
        self.udp.bind(uinfo)
        self.udp_port = self.udp.getsockname()[1]
        self.stop = False
        threading.Thread(target=self._tcp_loop, daemon=True).start()
        threading.Thread(target=self._udp_loop, daemon=True).start()

    def _tcp_loop(self):
        self.tcp.settimeout(0.2)
        while not self.stop:
            try:
                c, _ = self.tcp.accept()
            except OSError:
                continue
            c.settimeout(2)
            try:
                self.seen.append(("tcp", c.recv(64).decode(errors="replace").strip()))
            except OSError:
                self.seen.append(("tcp", "<connected>"))
            c.close()

    def _udp_loop(self):
        self.udp.settimeout(0.2)
        while not self.stop:
            try:
                d, _ = self.udp.recvfrom(64)
                self.seen.append(("udp", d.decode(errors="replace").strip()))
            except OSError:
                continue

    def close(self):
        self.stop = True
        time.sleep(0.3)
        self.tcp.close()
        self.udp.close()


PERL_PROBE = r'''
use IO::Socket::IP;
my ($proto, $host, $port, $tag) = @ARGV;
my $s = IO::Socket::IP->new(PeerHost => $host, PeerPort => $port, Proto => $proto, Timeout => 3);
if (!$s) { print "FAIL $!\n"; exit 2 }
my $msg = "$tag\n";
if ($proto eq "udp" && $port == 53) {
  # a DNS query for example.com (A); success means a reply came back
  $msg = pack("n n n n n n", 0x4242, 0x0100, 1, 0, 0, 0) . "\x07example\x03com\x00" . pack("n n", 1, 1);
}
if (!defined $s->send($msg)) { print "FAIL send $!\n"; exit 2 }
if ($proto eq "udp" && $port == 53) {
  my $buf; my $rin = ""; vec($rin, fileno($s), 1) = 1;
  if (!select($rin, undef, undef, 3)) { print "FAIL no reply\n"; exit 2 }
  $s->recv($buf, 512);
  if (length($buf) < 12) { print "FAIL short reply\n"; exit 2 }
}
print "OK\n"; exit 0
'''

DENIED = "Operation not permitted"


def probe(jail_profile, proto, host, port, tag):
    """Runs the perl client, jailed (through /bin/sh, so a child process is
    what connects) or not."""
    cmd = [PERL, "-e", PERL_PROBE, proto, host, str(port), tag]
    if jail_profile:
        quoted = " ".join("'" + a.replace("'", "'\\''") + "'" for a in cmd)
        cmd = ["/usr/bin/sandbox-exec", "-f", jail_profile, "/bin/sh", "-c", quoted]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=20)
    return r.returncode == 0 and "OK" in r.stdout, (r.stdout + r.stderr).strip()[-200:]


# ---------------------------------------------------------------- preflight

def preflight(evidence=None):
    if platform.system() != "Darwin":
        print("✖ the sandbox-exec jail is macOS only (Linux uses --linux containers)")
        return False
    if not os.path.exists("/usr/bin/sandbox-exec"):
        print("✖ /usr/bin/sandbox-exec is missing: use the network-isolated VM instead (§11.1, K11)")
        return False
    work = tempfile.mkdtemp(prefix="tc-jail-preflight-")
    rows = []
    notes = []
    ok_all = True

    def row(name, ok, detail=""):
        nonlocal ok_all
        ok_all &= ok
        rows.append({"check": name, "ok": ok, "detail": detail})
        print(f"{'✔' if ok else '✖'} {name}{' — ' + detail if detail and not ok else ''}")

    try:
        work = os.path.realpath(work)   # the sandbox matches real paths (/var → /private/var)
        decoy_read = os.path.join(work, "decoy-read.txt")
        decoy_write = os.path.join(work, "decoy-write")
        os.makedirs(decoy_write)
        with open(decoy_read, "w") as f:
            f.write("decoy\n")
        prof = os.path.join(work, "jail.sb")
        with open(prof, "w") as f:
            f.write(make_profile(decoy_read, decoy_write))
        r = subprocess.run(["/usr/bin/sandbox-exec", "-f", prof, "/usr/bin/true"], capture_output=True, text=True)
        row("J1 sandbox-exec applies a profile", r.returncode == 0, r.stderr.strip())
        if r.returncode != 0:
            print("✖ the sandbox cannot be applied in this session: nothing below could prove anything")
            raise SystemExit(1)
        # Off-host numeric targets (§25.3 item 10). The jail's denial must
        # show as EPERM inside (the sandbox refused before any routing),
        # with an outside control that succeeds on this machine. IPv6 is
        # accepted on EPERM alone when this machine has no IPv6 route.
        for fam, host in (("ipv4", CANARY_V4), ("ipv6", CANARY_V6)):
            for proto, port in (("tcp", 80), ("udp", 53)):
                out_ok, out_d = probe(None, proto, host, port, f"outside-{fam}-{proto}")
                in_ok, in_d = probe(prof, proto, host, port, f"inside-{fam}-{proto}")
                no_route = (not out_ok) and fam == "ipv6" and ("No route" in out_d or "unreachable" in out_d)
                row(f"J4 {fam} {proto} control from outside reaches {host} (or this machine has no {fam} route)",
                    out_ok or no_route, out_d)
                row(f"J5 {fam} {proto} to {host} from inside the jail (child process) is refused by the sandbox",
                    (not in_ok) and in_d.startswith("FAIL") and DENIED in in_d, in_d)
                if no_route:
                    notes.append(f"{fam} {proto}: no route outside; denial shown by EPERM inside only")
        # Own non-loopback addresses count as localhost to the sandbox: the
        # traffic stays on this machine. Recorded, not counted.
        v4, v6 = local_addresses()
        for fam, addr in (("ipv4", v4), ("ipv6", v6)):
            if not addr:
                continue
            c = Canary(addr)
            try:
                in_ok, _ = probe(prof, "tcp", addr, c.tcp_port, f"inside-own-{fam}")
                notes.append(f"own {fam} address {addr}: reachable from inside = {in_ok} (seatbelt treats it as localhost)")
            finally:
                c.close()
        # Loopback stays usable (fake provider / upstream).
        lo = Canary("127.0.0.1")
        try:
            in_ok, in_d = probe(prof, "tcp", "127.0.0.1", lo.tcp_port, "inside-loopback")
            time.sleep(0.3)
            row("J6 loopback TCP from inside the jail works (fakes live there)",
                in_ok and "inside-loopback" in [t for _, t in lo.seen], in_d)
        finally:
            lo.close()
        # Files: decoys prove the rule shapes; live paths are only checked in the profile text.
        r_out = subprocess.run(["/bin/cat", decoy_read], capture_output=True, text=True)
        r_in = subprocess.run(["/usr/bin/sandbox-exec", "-f", prof, "/bin/sh", "-c", f"/bin/cat '{decoy_read}'"],
                              capture_output=True, text=True)
        row("J7 a read-denied file is readable outside and refused inside",
            r_out.returncode == 0 and r_in.returncode != 0 and "decoy" not in r_in.stdout, r_in.stderr.strip())
        w_in = subprocess.run(["/usr/bin/sandbox-exec", "-f", prof, "/bin/sh", "-c", f"/usr/bin/touch '{decoy_write}/x'"],
                              capture_output=True, text=True)
        row("J8 a write-denied folder refuses writes from inside",
            w_in.returncode != 0 and not os.path.exists(os.path.join(decoy_write, "x")), w_in.stderr.strip())
        for path in read_denied_paths():
            if not os.path.exists(path):
                continue
            ri = subprocess.run(["/usr/bin/sandbox-exec", "-f", prof, "/bin/ls", path], capture_output=True, text=True)
            row(f"J9 reading {path} is refused inside", ri.returncode != 0, ri.stdout[:80])
        text = make_profile()
        missing = [p for _, p in LIVE_PATHS if sb_quote(p) not in text]
        row("J10 every live Briglia path is read- and write-denied in the profile", not missing, f"missing {missing}")
        row("J11 the profile never allows network* on a local ip",
            not re.search(r"\(allow network\*\s+\(local ip", text), "")
    finally:
        shutil.rmtree(work, ignore_errors=True)
    if evidence:
        with open(evidence, "w") as f:
            json.dump({"time": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "macos": platform.mac_ver()[0],
                       "rows": rows, "notes": notes}, f, indent=1)
    for n in notes:
        print(f"  note: {n}")
    print(f"preflight: {'PASSED' if ok_all else 'FAILED'} ({sum(r['ok'] for r in rows)}/{len(rows)})")
    return ok_all


# ---------------------------------------------------------------- run

def loopback_url(u):
    p = urlparse(u)
    return p.scheme in ("http", "https") and p.hostname in ("127.0.0.1", "::1", "localhost") and p.port is not None


def lab_env(lab, extra):
    env = {
        "HOME": f"{lab}/home",
        "CFFIXED_USER_HOME": f"{lab}/home",
        "XDG_CONFIG_HOME": f"{lab}/home/.config",
        "XDG_DATA_HOME": f"{lab}/home/.local/share",
        "XDG_STATE_HOME": f"{lab}/home/.local/state",
        "XDG_CACHE_HOME": f"{lab}/home/.cache",
        "TMPDIR": f"{lab}/tmp/",
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "LANG": "C.UTF-8",
        "TZ": "UTC",
    }
    for kv in extra:
        k, _, v = kv.partition("=")
        if not k.startswith("BRIGLIA_PACK_TEST_"):
            raise SystemExit(f"✖ --env accepts BRIGLIA_PACK_TEST_* only (got {k})")
        env[k] = v
    return env


def run(a):
    if not (a.fake_provider and a.fake_upstream):
        print("✖ refusing to start: --fake-provider and --fake-upstream are required (§11.1)")
        return 2
    if not (loopback_url(a.fake_provider) and loopback_url(a.fake_upstream)):
        print("✖ refusing to start: the fake provider and upstream must be loopback URLs with a port")
        return 2
    if not os.path.isfile(a.binary):
        print(f"✖ no binary at {a.binary}")
        return 2
    lab = tempfile.mkdtemp(prefix="tc-lab-")
    for sub in ("home/.config", "home/.local/share", "home/.local/state", "home/.cache", "tmp", "bin"):
        os.makedirs(os.path.join(lab, sub), exist_ok=True)
    try:
        exe = os.path.join(lab, "bin", LAB_NAME)
        shutil.copy2(a.binary, exe)
        src_dir = os.path.dirname(os.path.realpath(a.binary))
        for bundle in ("briglia-cli_briglia.bundle", "briglia-cli_briglia.resources"):
            if os.path.exists(os.path.join(src_dir, bundle)):
                os.symlink(os.path.join(src_dir, bundle), os.path.join(lab, "bin", bundle))
        env = lab_env(lab, a.env)
        env["TC_LAB_FAKE_PROVIDER"] = a.fake_provider
        env["TC_LAB_FAKE_UPSTREAM"] = a.fake_upstream
        if a.linux:
            if not a.image:
                print("✖ --linux needs --image")
                return 2
            cmd = ["docker", "run", "--rm", "--network", "none", "-v", f"{lab}:{lab}", "-w", lab]
            for k, v in env.items():
                cmd += ["-e", f"{k}={v}"]
            cmd += [a.image, exe] + a.args
            # Prove the container has no network first.
            chk = subprocess.run(["docker", "run", "--rm", "--network", "none", a.image, "sh", "-c",
                                  "cat /proc/net/route | tail -n +2 | wc -l"], capture_output=True, text=True)
            if chk.returncode != 0 or chk.stdout.strip() != "0":
                print(f"✖ the container is not network-isolated (routes: {chk.stdout.strip()!r})")
                return 2
        else:
            if not preflight(a.evidence):
                print("✖ refusing to run: the jail's denial is not proven on this machine")
                return 2
            prof = os.path.join(lab, "jail.sb")
            with open(prof, "w") as f:
                f.write(make_profile())
            cmd = ["/usr/bin/sandbox-exec", "-f", prof, exe] + a.args
        print(f"▶ jailed: {LAB_NAME} {' '.join(a.args)}  (lab {lab})", flush=True)
        r = subprocess.run(cmd, env=env, cwd=lab)
        return r.returncode
    finally:
        if a.keep:
            print(f"lab kept: {lab}")
        else:
            subprocess.run(["/bin/chmod", "-R", "u+w", lab], capture_output=True)
            shutil.rmtree(lab, ignore_errors=True)
        dom = os.path.join(HOME, "Library", "Preferences", f"{LAB_NAME}.plist")
        if os.path.exists(dom):
            subprocess.run(["/usr/bin/defaults", "delete", LAB_NAME], capture_output=True)


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("profile")
    pf = sub.add_parser("preflight")
    pf.add_argument("--evidence")
    r = sub.add_parser("run")
    r.add_argument("--binary", required=True)
    r.add_argument("--fake-provider")
    r.add_argument("--fake-upstream")
    r.add_argument("--env", action="append", default=[])
    r.add_argument("--keep", action="store_true")
    r.add_argument("--evidence")
    r.add_argument("--linux", action="store_true")
    r.add_argument("--image")
    r.add_argument("args", nargs=argparse.REMAINDER)
    a = p.parse_args()
    if a.cmd == "profile":
        sys.stdout.write(make_profile())
        return 0
    if a.cmd == "preflight":
        return 0 if preflight(a.evidence) else 1
    if a.args and a.args[0] == "--":
        a.args = a.args[1:]
    return run(a)


if __name__ == "__main__":
    sys.exit(main())
