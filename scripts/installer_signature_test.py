#!/usr/bin/env python3
"""The installer's stock-macOS signature verifier (plan §35.4).

`scripts/get-briglia.sh` embeds an Ed25519 verifier (a port of TweetNaCl-js's
verify path) and a JXA wrapper. This test runs the EXACT embedded bytes:

  python3 scripts/installer_signature_test.py core
      RFC 8032 vectors + the full Wycheproof ed25519 set against the embedded
      core (under node, or osascript on macOS).
  python3 scripts/installer_signature_test.py gen-openssl N OUT.json
      (Linux, OpenSSL 3 CLI) N fresh keys/messages signed by OpenSSL, each
      also with a flipped signature bit, a flipped message bit and S + L, and
      OpenSSL's own verdict for every case.
  python3 scripts/installer_signature_test.py crosscheck IN.json
      the embedded core's verdict must equal OpenSSL's for every case.
  python3 scripts/installer_signature_test.py e2e
      (macOS) the installer itself against a local staged release signed with
      a test key: good, tampered payload/signature, wrong keyId, expired,
      malformed JSON, truncated, unreadable envelope; every failure exits
      non-zero and never requests the TLS-only tarball; a failed capability
      check takes the disclosed TLS-only path.
  python3 scripts/installer_signature_test.py nondarwin-identity
      the non-Darwin branch of the installer is the pre-M6c text (Linux
      behaviour unchanged), apart from the listed 0.2.78 additions (the
      signed-only switch, the shared placement lock).
  python3 scripts/installer_signature_test.py placement
      (macOS or Linux) the installer's placement block alone: it waits for
      the shared placement lock another process holds, gives up after
      BRIGLIA_INSTALL_LOCK_WAIT without placing anything, places with a free
      lock file, and leaves the lock file.
"""
import fcntl
import base64
import hashlib
import http.server
import json
import os
import random
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
INSTALLER = ROOT / "scripts/get-briglia.sh"
WYCHEPROOF = ROOT / "scripts/fixtures/wycheproof/ed25519_test.json"
L = 2**252 + 27742317777372353535851937790883648493

FAILS = []
COUNT = [0]


def check(name, ok, detail=""):
    COUNT[0] += 1
    if ok:
        print(f"  ✔ {name}")
    else:
        FAILS.append(name)
        print(f"  ✖ {name}" + (f"\n      {detail[:600]}" if detail else ""))


def embedded():
    src = INSTALLER.read_text()
    m = re.search(r"cat > \"\$1\" <<'JSEOF'\n(.*?)\nJSEOF\n", src, re.S)
    assert m, "no embedded JXA verifier"
    body = m.group(1)
    core = re.search(r"(// BEGIN BRIGLIA ED25519 CORE\n.*?// END BRIGLIA ED25519 CORE)", body, re.S)
    assert core, "no core markers"
    return body, core.group(1)


def run_core(cases):
    """cases: [[sig_hex, msg_hex, pk_hex], ...] -> [bool]. node when present, else osascript."""
    _, core = embedded()
    with tempfile.TemporaryDirectory() as d:
        Path(d, "cases.json").write_text(json.dumps(cases))
        node = shutil.which("node")
        if node:
            js = core + """
;const fs=require('fs');const c=JSON.parse(fs.readFileSync(process.argv[2]));
const H=BrigliaEd25519.hex;process.stdout.write(JSON.stringify({self:BrigliaEd25519.selfCheck(),
r:c.map(x=>BrigliaEd25519.verify(H(x[0]),H(x[1]),H(x[2])))}));"""
            Path(d, "run.js").write_text(js)
            out = subprocess.run([node, str(Path(d, "run.js")), str(Path(d, "cases.json"))], capture_output=True, text=True, check=True).stdout
        else:
            js = core + """
ObjC.import('Foundation');
function run(argv){var t=ObjC.unwrap($.NSString.stringWithContentsOfFileEncodingError($(argv[0]),4,null));
var c=JSON.parse(t),H=BrigliaEd25519.hex;return JSON.stringify({self:BrigliaEd25519.selfCheck(),
r:c.map(function(x){return BrigliaEd25519.verify(H(x[0]),H(x[1]),H(x[2]));})});}"""
            Path(d, "run.js").write_text(js)
            out = subprocess.run(["/usr/bin/osascript", "-l", "JavaScript", str(Path(d, "run.js")), str(Path(d, "cases.json"))],
                                 capture_output=True, text=True, check=True).stdout
        res = json.loads(out)
        return res["self"], res["r"]


def cmd_core():
    print("embedded core: RFC 8032 + Wycheproof")
    rfc = [
        ["e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b", "", "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"],
        ["92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00", "72", "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c"],
        ["6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a", "af82", "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025"],
    ]
    d = json.loads(WYCHEPROOF.read_text())
    cases, want, ids = [], [], []
    for g in d["testGroups"]:
        for t in g["tests"]:
            cases.append([t["sig"], t["msg"], g["publicKey"]["pk"]])
            want.append(t["result"])
            ids.append(f"tc{t['tcId']} {t['comment']}")
    selfok, r = run_core(rfc + cases)
    check("self-check passes", selfok is True)
    check("RFC 8032 TEST 1-3 verify", r[:3] == [True, True, True])
    wr = r[3:]
    bad = [ids[i] for i in range(len(wr)) if want[i] != "acceptable" and wr[i] != (want[i] == "valid")]
    check(f"Wycheproof ed25519: {len(wr)} cases, {d['numberOfTests']} expected", len(wr) == d["numberOfTests"])
    check("Wycheproof ed25519: every valid/invalid verdict matches", not bad, "; ".join(bad[:10]))


def openssl3():
    exe = os.environ.get("OPENSSL_BIN", "openssl")
    v = subprocess.run([exe, "version"], capture_output=True, text=True).stdout
    if not v.startswith("OpenSSL 3"):
        sys.exit(f"needs OpenSSL 3, found: {v.strip()}")
    return exe


def cmd_gen(n, out):
    ossl = openssl3()
    rnd = random.Random(int.from_bytes(os.urandom(8), "big"))
    cases = []
    with tempfile.TemporaryDirectory() as d:
        D = Path(d)
        for i in range(n):
            subprocess.run([ossl, "genpkey", "-algorithm", "ed25519", "-out", str(D / "k.pem")], check=True, capture_output=True)
            der = subprocess.run([ossl, "pkey", "-in", str(D / "k.pem"), "-pubout", "-outform", "DER"], check=True, capture_output=True).stdout
            pk = der[-32:]
            subprocess.run([ossl, "pkey", "-in", str(D / "k.pem"), "-pubout", "-out", str(D / "p.pem")], check=True, capture_output=True)
            msg = os.urandom(rnd.choice([2, 1, 31, 64, 111, 112, 127, 128, 129, 1000, rnd.randrange(1, 5000)]))  # OpenSSL 3.0 pkeyutl refuses empty input; RFC 8032 TEST 1 covers it
            (D / "m").write_bytes(msg)
            sig = subprocess.run([ossl, "pkeyutl", "-sign", "-rawin", "-inkey", str(D / "k.pem"), "-in", str(D / "m")],
                                 check=True, capture_output=True).stdout
            variants = [(sig, msg, "good")]
            bs = bytearray(sig); bs[rnd.randrange(64)] ^= 1 << rnd.randrange(8); variants.append((bytes(bs), msg, "sigbit"))
            if msg:
                bm = bytearray(msg); bm[rnd.randrange(len(msg))] ^= 1 << rnd.randrange(8); variants.append((sig, bytes(bm), "msgbit"))
            s = int.from_bytes(sig[32:], "little") + L
            if s < 2**256:
                variants.append((sig[:32] + s.to_bytes(32, "little"), msg, "s_plus_l"))
            for vs, vm, kind in variants:
                (D / "vs").write_bytes(vs); (D / "vm").write_bytes(vm)
                rc = subprocess.run([ossl, "pkeyutl", "-verify", "-rawin", "-pubin", "-inkey", str(D / "p.pem"), "-in", str(D / "vm"),
                                     "-sigfile", str(D / "vs")], capture_output=True).returncode
                cases.append({"sig": vs.hex(), "msg": vm.hex(), "pk": pk.hex(), "kind": kind, "openssl": rc == 0})
            if (i + 1) % 500 == 0:
                print(f"  {i + 1}/{n} keys", flush=True)
    Path(out).write_text(json.dumps({"openssl": subprocess.run([ossl, "version"], capture_output=True, text=True).stdout.strip(),
                                     "cases": cases}))
    print(f"wrote {len(cases)} cases from {n} keys to {out}")


def cmd_crosscheck(path):
    data = json.loads(Path(path).read_text())
    cases = data["cases"]
    print(f"cross-check against {data['openssl']}: {len(cases)} cases")
    _, r = run_core([[c["sig"], c["msg"], c["pk"]] for c in cases])
    diff = [f"{c['kind']} openssl={c['openssl']} core={v}" for c, v in zip(cases, r) if v != c["openssl"]]
    check("every case: the embedded core's verdict equals OpenSSL 3's", not diff, "; ".join(diff[:10]))
    goods = sum(1 for c in cases if c["kind"] == "good")
    check(f"OpenSSL accepted all {goods} genuine signatures", all(c["openssl"] for c in cases if c["kind"] == "good"))
    check("OpenSSL rejected every altered signature", not any(c["openssl"] for c in cases if c["kind"] != "good"))


# ---------------------------------------------------------------- e2e (macOS)

class Quiet(http.server.SimpleHTTPRequestHandler):
    log = []

    def log_message(self, *a):
        pass

    def do_GET(self):
        Quiet.log.append(self.path)
        return super().do_GET()


def make_key():
    exe = shutil.which("node")
    if not exe:
        sys.exit("e2e needs node to make a test signing key")
    return exe


def sign_env(node, payload, mode):
    js = r"""
const c=require('crypto');const p=Buffer.from(process.argv[1],'base64');const mode=process.argv[2];
const {publicKey,privateKey}=c.generateKeyPairSync('ed25519');
const pub=publicKey.export({format:'der',type:'spki'}).subarray(12);
const fp=c.createHash('sha256').update(pub).digest('hex').slice(0,16);
let keyId='briglia-cli-release-v1-'+fp; if(mode==='wrongkey') keyId='briglia-cli-release-v1-0000000000000000';
const input=Buffer.concat([Buffer.from('ada-release-envelope-v1\0briglia-cli\0'+keyId+'\0'),p]);
let sig=c.sign(null,input,privateKey); if(mode==='badsig'){sig=Buffer.from(sig);sig[5]^=4;}
let pay=p; if(mode==='badpayload'){pay=Buffer.from(p);pay[pay.length-3]^=1;}
process.stdout.write(JSON.stringify({pub:pub.toString('hex'),env:{format:'ada-release-envelope-v1',channel:'briglia-cli',keyId,
payload:pay.toString('base64'),signature:sig.toString('base64')}}));"""
    out = subprocess.run([node, "-e", js, base64.b64encode(payload).decode(), mode], capture_output=True, text=True, check=True).stdout
    return json.loads(out)


def cmd_e2e():
    if sys.platform != "darwin":
        sys.exit("e2e runs on macOS")
    node = make_key()
    print("installer end-to-end (stock-macOS JXA path)")
    with tempfile.TemporaryDirectory() as d:
        D = Path(d)
        rel = D / "rel"
        version = "0.2.99"
        stage = D / "stage"
        (stage / "briglia-cli_briglia.bundle").mkdir(parents=True)
        (stage / "briglia").write_text("#!/bin/sh\ncase \"$1\" in --version) echo 'briglia 0.2.99';; esac\nexit 0\n")
        (stage / "briglia").chmod(0o755)
        tgz = D / "briglia-macos-arm64.tar.gz"
        with tarfile.open(tgz, "w:gz") as t:
            t.add(stage / "briglia", "briglia")
            t.add(stage / "briglia-cli_briglia.bundle", "briglia-cli_briglia.bundle")
        sha = hashlib.sha256(tgz.read_bytes()).hexdigest()
        for sub in [f"download/v{version}", "latest/download"]:
            (rel / sub).mkdir(parents=True, exist_ok=True)
        shutil.copy(tgz, rel / f"download/v{version}/briglia-macos-arm64.tar.gz")
        shutil.copy(tgz, rel / "latest/download/briglia-macos-arm64.tar.gz")
        (rel / "latest/download/briglia-macos-arm64.tar.gz.sha256").write_text(sha + "  briglia-macos-arm64.tar.gz\n")

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), lambda *a, **k: Quiet(*a, directory=str(rel), **k))
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{srv.server_address[1]}"

        def manifest(expires="2099-01-01T00:00:00Z"):
            return json.dumps({"schema": 1, "channel": "briglia-cli", "version": version, "published": "2026-01-01T00:00:00Z",
                               "expires": expires, "platforms": {"macos-arm64": {
                                   "url": f"{base}/download/v{version}/briglia-macos-arm64.tar.gz", "sha256": sha, "size": tgz.stat().st_size}}}).encode()

        def attempt(label, mode="good", env_bytes=None, payload=None, unreadable=False, force_selfcheck_fail=False, python_shim=False,
                    extra_env=None, hold_lock=False):
            signed = sign_env(node, payload if payload is not None else manifest(), mode)
            script = INSTALLER.read_text()
            script = re.sub(r'BRIGLIA_RELEASE_PUBKEY_HEX="[0-9a-f]*" # STAMP-INSTALLER-KEY',
                            f'BRIGLIA_RELEASE_PUBKEY_HEX="{signed["pub"]}" # STAMP-INSTALLER-KEY', script)
            if force_selfcheck_fail:
                script = script.replace("verify(bad, hex(v[1][1]), hex(v[1][0]))) return false;", "true) return false;", 1)
            sp = D / f"install-{label}.sh"
            sp.write_text(script)
            envp = rel / "latest/download/manifest.sig.json"
            if envp.exists():
                envp.chmod(0o644)
            envp.write_bytes(env_bytes if env_bytes is not None else json.dumps(signed["env"]).encode())
            if unreadable:
                envp.chmod(0o000)
            home = D / f"home-{label}"
            home.mkdir()
            dest = home / "bin"
            Quiet.log.clear()
            path = f"{dest}:/usr/bin:/bin:/usr/sbin:/sbin"
            if python_shim:
                shim = home / "shim"
                shim.mkdir()
                (shim / "python3").write_text("#!/bin/sh\nexit 1\n")
                (shim / "python3").chmod(0o755)
                path = f"{shim}:{path}"
            env = {"PATH": path, "HOME": str(home), "SHELL": "/bin/zsh",
                   "BRIGLIA_RELEASE_BASE": base, "BRIGLIA_INSTALL_DIR": str(dest), "SSH_CONNECTION": "x"}
            env.update(extra_env or {})
            held = None
            if hold_lock:
                dest.mkdir(parents=True, exist_ok=True)
                held = open(dest / ".briglia-install.lock", "a")
                fcntl.flock(held, fcntl.LOCK_EX)
            try:
                p = subprocess.run(["/bin/bash", str(sp)], env=env, capture_output=True, text=True, timeout=120)
            finally:
                if held:
                    held.close()
            envp.chmod(0o644)
            return p, list(Quiet.log), dest

        p, log, dest = attempt("good")
        check("good release: installs via the signed path", p.returncode == 0 and "✔ signed release metadata verified: Briglia CLI 0.2.99" in p.stdout
              and (dest / "briglia").exists(), p.stdout + p.stderr)
        check("good release: no python3, no TLS-only tarball request",
              "/latest/download/briglia-macos-arm64.tar.gz" not in log and "python3" not in (p.stdout + p.stderr), str(log))
        cases = [("badsig", dict(mode="badsig"), "RELEASE SIGNATURE VERIFICATION FAILED"),
                 ("badpayload", dict(mode="badpayload"), "RELEASE SIGNATURE VERIFICATION FAILED"),
                 ("wrongkey", dict(mode="wrongkey"), "could not be checked"),
                 ("expired", dict(payload=manifest("2020-01-01T00:00:00Z")), "could not be checked"),
                 ("malformed", dict(env_bytes=b"{not json"), "could not be checked"),
                 ("truncated", dict(env_bytes=b'{"format":"ada-release-envelope-v1","channel":"briglia-cli","keyId":"briglia-cli'), "could not be checked"),
                 ("unreadable", dict(unreadable=True), "")]
        for label, kw, text in cases:
            p, log, dest = attempt(label, **kw)
            tls = [x for x in log if x.startswith("/latest/download/briglia-macos-arm64.tar.gz")]
            check(f"{label}: aborts, installs nothing, never requests the TLS-only tarball",
                  p.returncode != 0 and not (dest / "briglia").exists() and not tls and (text in p.stdout),
                  f"rc={p.returncode} log={log}\n{p.stdout}{p.stderr}")
        p, log, dest = attempt("selfcheck-fails-python", force_selfcheck_fail=True)
        ossl3 = Path("/opt/homebrew/opt/openssl@3/bin/openssl").exists() or Path("/usr/local/opt/openssl@3/bin/openssl").exists()
        if ossl3 and subprocess.run(["/usr/bin/xcode-select", "-p"], capture_output=True).returncode == 0:
            check("failed JXA capability on a developer Mac: python3 + OpenSSL 3 verify instead",
                  p.returncode == 0 and "✔ signed release metadata verified" in p.stdout, p.stdout + p.stderr)
        else:
            print("  · no developer tools/OpenSSL 3 here: the python3 + openssl fallback was not exercised")
        p, log, dest = attempt("selfcheck-fails", force_selfcheck_fail=True, python_shim=True)
        check("failed capability check (JXA and python3 both unavailable): the disclosed TLS-only line, then the checksum path",
              p.returncode == 0 and "This Mac's built-in tools could not verify the release signature here" in p.stdout
              and "/latest/download/manifest.sig.json" not in log, p.stdout + p.stderr + str(log))
        # BRIGLIA_SIGNED_ONLY=1: no TLS-only fallback.
        p, log, dest = attempt("signed-only-no-verifier", force_selfcheck_fail=True, python_shim=True,
                               extra_env={"BRIGLIA_SIGNED_ONLY": "1"})
        check("signed-only without a working verifier: stops before any download or placement",
              p.returncode != 0 and "BRIGLIA_SIGNED_ONLY=1" in p.stdout and not (dest / "briglia").exists()
              and not [x for x in log if "briglia-macos-arm64.tar.gz" in x], p.stdout + p.stderr + str(log))
        p, log, dest = attempt("signed-only-good", extra_env={"BRIGLIA_SIGNED_ONLY": "1"})
        check("signed-only with a working verifier: installs through the signed path",
              p.returncode == 0 and "✔ signed release metadata verified" in p.stdout and (dest / "briglia").exists(),
              p.stdout + p.stderr)
        p, log, dest = attempt("signed-only-badsig", mode="badsig", extra_env={"BRIGLIA_SIGNED_ONLY": "1"})
        check("signed-only with a bad signature: aborts, installs nothing",
              p.returncode != 0 and not (dest / "briglia").exists(), p.stdout + p.stderr)
        # The shared placement lock.
        p, log, dest = attempt("lock-held", hold_lock=True, extra_env={"BRIGLIA_INSTALL_LOCK_WAIT": "2"})
        check("placement while another writer holds the shared lock: waits, then gives up, nothing placed",
              p.returncode != 0 and "Another install is placing Briglia" in p.stdout and not (dest / "briglia").exists(),
              p.stdout + p.stderr)
        p, log, dest = attempt("lock-free")
        lock_left = (dest / ".briglia-install.lock").exists()
        check("a normal install takes the lock, places, and leaves the free lock file", p.returncode == 0 and lock_left
              and (dest / "briglia").exists(), p.stdout + p.stderr)
        srv.shutdown()


def cmd_nondarwin_identity():
    """The Linux branch: the detection block and the openssl branch are the
    pre-M6c text (base commit given as BASE, default 9f2434e9)."""
    base = os.environ.get("BASE", "9f2434e9")
    old = subprocess.run(["git", "-C", str(ROOT), "show", f"{base}:scripts/get-briglia.sh"], capture_output=True, text=True, check=True).stdout
    new = INSTALLER.read_text()
    loop_old = re.search(r'OPENSSL=""\n(if \[ -n "\$BRIGLIA_RELEASE_PUBKEY_HEX" \] && command -v python3.*?\nfi\n)', old, re.S).group(1)
    check("non-Darwin detection block is the pre-M6c text", "else\n" + loop_old + "fi\n" in new)
    branch_old = re.search(r'\nif \[ -n "\$OPENSSL" \]; then\n(.*?)\nelse\n    if \[ -n "\$BRIGLIA_RELEASE_PUBKEY_HEX" \]; then', old, re.S).group(1)
    check("python3 + openssl branch is the pre-M6c text", "\nelif [ -n \"$OPENSSL\" ]; then\n" + branch_old + "\nelse\n" in new)
    check("the Linux TLS-only message is unchanged",
          'echo "⚠ This system lacks python3 or an Ed25519-capable openssl, so the release"' in new)
    tail_old = old[old.index('tar -xzf "$TMP/$TARBALL" -C "$TMP"'):]
    # The listed 0.2.78 change after the download: the placement under the
    # shared lock, between markers; its root (sudo) branch is the old text.
    block = re.search(r"# >>> placement\n.*?# <<< placement\n", new, re.S)
    old_place = ('$SUDO install -m 755 "$TMP/briglia" "$DEST_DIR/briglia"\n'
                 '$SUDO rm -rf "${DEST_DIR:?}/$BUNDLE_NAME"\n'
                 '$SUDO cp -R "$TMP/$BUNDLE_NAME" "$DEST_DIR/$BUNDLE_NAME"\n')
    normalized = new[:block.start()] + old_place + new[block.end():] if block else new
    root_steps = [line.strip() for line in old_place.splitlines()]
    positions = [block.group(0).find(step) for step in root_steps] if block else [-1]
    check("everything after the download is unchanged, apart from the marked placement block (its root branch runs the old three steps, in order)",
          block is not None and normalized.endswith(tail_old)
          and all(p >= 0 for p in positions) and positions == sorted(positions))
    signed_only = re.search(r'\nelse\n    if \[ "\$\{BRIGLIA_SIGNED_ONLY:-\}" = "1" \]; then\n.*?\n        exit 1\n    fi\n', new, re.S)
    check("the signed-only stop is the first thing the TLS-only branch does", signed_only is not None)


def cmd_placement():
    """The placement block alone, as the installer runs it (bash, set -euo
    pipefail), against a temp install folder."""
    text = INSTALLER.read_text()
    block = re.search(r"# >>> placement\n.*?# <<< placement\n", text, re.S).group(0)
    osname = subprocess.run(["uname", "-s"], capture_output=True, text=True).stdout.strip()
    if osname != "Darwin" and not shutil.which("flock"):
        print("  · no flock here: the unlocked fallback is the placement")
    with tempfile.TemporaryDirectory() as d:
        D = Path(d)
        src, dest = D / "tmp", D / "bin"
        bundle = "briglia-cli_briglia.bundle" if osname == "Darwin" else "briglia-cli_briglia.resources"
        (src / bundle).mkdir(parents=True)
        (src / bundle / "res.txt").write_text("r")
        (src / "briglia").write_text("#!/bin/sh\nexit 0\n")
        dest.mkdir()
        script = (f'set -euo pipefail\nOS="{osname}"\nSUDO=""\nTMP="{src}"\nDEST_DIR="{dest}"\nBUNDLE_NAME="{bundle}"\n'
                  + block + 'echo PLACED\n')
        def run(wait, hold):
            held = None
            if hold:
                held = open(dest / ".briglia-install.lock", "a")
                fcntl.flock(held, fcntl.LOCK_EX)
            try:
                return subprocess.run(["/bin/bash", "-c", script], env={**os.environ, "BRIGLIA_INSTALL_LOCK_WAIT": str(wait)},
                                      capture_output=True, text=True, timeout=60)
            finally:
                if held:
                    held.close()
        p = run(1, hold=True)
        locked = osname == "Darwin" or bool(shutil.which("flock"))
        if locked:
            check("held by another process: gives up after the wait, nothing placed",
                  p.returncode != 0 and "Another install is placing Briglia" in p.stdout and not (dest / "briglia").exists(),
                  p.stdout + p.stderr)
        p = run(1, hold=False)
        check("free: places the binary and the bundle", p.returncode == 0 and "PLACED" in p.stdout
              and (dest / "briglia").exists() and (dest / bundle / "res.txt").exists(), p.stdout + p.stderr)
        if locked:
            check("the free lock file stays, and nothing else is left beside the placed files",
                  sorted(x.name for x in dest.iterdir()) == sorted([".briglia-install.lock", "briglia", bundle]))
        p = run(1, hold=False)
        check("again with the lock file already there: places (a free lock file is harmless)", p.returncode == 0 and "PLACED" in p.stdout,
              p.stdout + p.stderr)


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    cmd = sys.argv[1]
    if cmd == "core":
        cmd_core()
    elif cmd == "gen-openssl":
        cmd_gen(int(sys.argv[2]), sys.argv[3])
        return
    elif cmd == "crosscheck":
        cmd_crosscheck(sys.argv[2])
    elif cmd == "e2e":
        cmd_e2e()
    elif cmd == "nondarwin-identity":
        cmd_nondarwin_identity()
    elif cmd == "placement":
        cmd_placement()
    else:
        sys.exit(__doc__)
    print(f"{COUNT[0] - len(FAILS)}/{COUNT[0]} passed")
    sys.exit(1 if FAILS else 0)


if __name__ == "__main__":
    main()
