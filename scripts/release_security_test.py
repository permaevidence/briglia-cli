#!/usr/bin/env python3
"""Release tooling for signed security metadata (security plan v8 §4.4,
§15 items 3c and 7): the authorize-job checks with Codex's exact traces,
predecessor selection from the PUBLISHED history (never `latest`), the
alias lint, componentAdvisories forward-only rules, and the fragment that
build-manifest.sh signs. Standard library + openssl (for the signed fake
channel). No network: OSV and GitHub are local fakes.
"""
import contextlib
import http.server
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location("release_security", ROOT / ".github/scripts/release_security.py")
rs = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(rs)

passed = failed = 0


def check(label, ok, detail=""):
    global passed, failed
    if ok:
        passed += 1
        print(f"✔ {label}")
    else:
        failed += 1
        print(f"✖ {label}" + (f" — {detail}" if detail else ""))


def entry(id_, aliases=(), level="recommended", frm=101, fixed=135):
    return {"id": id_, "aliases": list(aliases), "level": level, "affectsFromSequence": frm, "fixedInSequence": fixed}


def payload(seq, cumulative=None, floor_r=0, floor_c=0, components=None, security=True, repo="o/r"):
    v = f"0.3.{seq}"
    p = {"schema": 1, "channel": "briglia-cli", "sequence": seq, "version": v,
         "published": "2026-10-01T00:00:00Z", "expires": "2027-03-30T00:00:00Z",
         "platforms": {"linux-x64": {"url": f"https://github.com/{repo}/releases/download/v{v}/briglia-linux-x64.tar.gz",
                                     "sha256": "a" * 64, "size": 10}}}
    if security:
        p["security"] = {"cumulative": cumulative or [], "securityFloor": {"recommended": floor_r, "critical": floor_c}}
    if components is not None:
        p["componentAdvisories"] = components
    return p


def spec(seq, cumulative=None, floor_r=0, floor_c=0, components=None, **extra):
    s = {"schema": 1, "forSequence": seq, "cumulative": cumulative or [],
         "securityFloor": {"recommended": floor_r, "critical": floor_c}}
    if components is not None:
        s["componentAdvisories"] = components
    s.update(extra)
    return s


def no_aliases(ids, base):
    return set()


def run(s, seq, history, lookup=no_aliases):
    return rs.authorize(s, seq, history, alias_lookup=lookup)


def refused_with(reasons, needle):
    return any(needle in r for r in reasons)


CVE = "CVE-2026-12345"
GHSA = "GHSA-abcd-efgh-ijkl"
H135 = payload(135, [entry(CVE, [GHSA], fixed=135)])
H136 = payload(136, [], floor_r=135)


def reintroduction():
    hist = [H135, H136]
    variants = {
        "(i) only as its GHSA": spec(137, [entry(GHSA, fixed=135)], floor_r=135),
        "(ii) with all historical IDs": spec(137, [entry(CVE, [GHSA], fixed=135)], floor_r=135),
        "(iv) after a merge beyond 16 members": spec(137, [entry(CVE, [f"GHSA-{i:04d}-aaaa-bbbb" for i in range(8)], fixed=135),
                                                         entry(GHSA, [f"GHSA-{i:04d}-cccc-dddd" for i in range(8)], fixed=135)], floor_r=135),
    }
    for label, s in variants.items():
        reasons = run(s, 137, hist)
        check(f"3c reintroduction {label} → rejected: 'fix already covered by a published floor'",
              refused_with(reasons, "already covered by a published floor"), "; ".join(reasons))
    # (iii) recommended fix whose fixedIn is ≤ the CRITICAL floor P published.
    hist3 = [payload(135, [entry(CVE, fixed=130)]), payload(136, [], floor_r=0, floor_c=130)]
    reasons = run(spec(137, [entry("GHSA-zzzz-zzzz-zzzz", fixed=130)], floor_c=130), 137, hist3)
    check("3c (iii) recommended re-entry with fixedIn ≤ securityFloor.critical → rejected",
          refused_with(reasons, "already covered by a published floor"), "; ".join(reasons))
    # Accepted: range correction above the floor, critical re-entry above the critical floor.
    ok = run(spec(137, [entry(CVE, [GHSA], fixed=137)], floor_r=135), 137, hist)
    check("3c range correction (fixedIn above the floor) → allowed", ok == [], "; ".join(ok))
    crit = run(spec(137, [entry(CVE, [GHSA], level="critical", fixed=136)], floor_r=135), 137, hist)
    check("3c critical re-entry above securityFloor.critical → allowed", crit == [], "; ".join(crit))
    check("3c missing or unverifiable predecessor → refused", run(spec(137), 137, []) != [])


def alias_lint():
    hist = [H135, H136]
    reentry = spec(137, [entry(GHSA, fixed=137)], floor_r=135)
    reasons = run(reentry, 137, hist)
    check("alias lint: above-floor entering entry omitting historical IDs → refused (identity completeness)",
          refused_with(reasons, "omits historical IDs"), "; ".join(reasons))
    other = spec(137, [entry("GHSA-qqqq-qqqq-qqqq", fixed=137)], floor_r=135)
    osv = run(other, 137, hist, lookup=lambda ids, base: {CVE})
    check("alias lint: OSV alias is an omitted published ID → refused", refused_with(osv, "OSV aliases"), "; ".join(osv))

    def broken(ids, base):
        raise OSError("OSV unreachable")
    down = run(other, 137, hist, lookup=broken)
    check("alias lint: lookup unavailable → refused", refused_with(down, "alias lookup unavailable"), "; ".join(down))
    skipped = dict(other, aliasLookup="skipped: OSV outage, reviewed by hand")
    check("alias lint: recorded aliasLookup 'skipped: …' → allowed", run(skipped, 137, hist, lookup=broken) == [])
    under = dict(spec(137, [entry("GHSA-qqqq-qqqq-qqqq", fixed=135)], floor_r=135), aliasLookup="skipped: x")
    check("alias lint: the skip never bypasses the floor rule",
          refused_with(run(under, 137, hist, lookup=broken), "already covered by a published floor"))


def item7():
    hist = [payload(120, [entry(CVE, fixed=120, frm=100)])]
    drop = run(spec(121), 121, hist)
    check("7 dropping a still-open entry (not covered by a floor) → refused", refused_with(drop, "dropped without a covering"))
    covered = run(spec(121, floor_r=120), 121, hist)
    check("7 dropping an entry covered by the floor of its level → allowed", covered == [], "; ".join(covered))
    crit = run(spec(121, [entry(CVE, fixed=120, frm=100), entry("BRIGLIA-INTERNAL-1", level="critical", fixed=121)]), 121, hist)
    check("7 critical entry without a named advisory → refused", refused_with(crit, "no named advisory"))
    rng = run(spec(121, [entry(CVE, fixed=120, frm=120)]), 121, hist)
    check("7 affectsFromSequence ≥ fixedInSequence → refused", refused_with(rng, "violates"))
    above = run(spec(121, [entry(CVE, fixed=122, frm=100)]), 121, hist)
    check("7 fixedInSequence above the release's own sequence → refused", refused_with(above, "violates"))
    shrink = run(spec(121, [entry(GHSA, fixed=120, frm=100)]), 121, [payload(120, [entry(CVE, [GHSA], fixed=120, frm=100)])])
    check("3a identity set lost a published ID (CVE dropped from the entry) → refused", refused_with(shrink, "only grow"))
    floor = run(spec(121, floor_r=100), 121, [payload(120, floor_r=110)])
    check("decreasing floor → refused", refused_with(floor, "decreasing security floor"))
    wrong = run(spec(999), 121, [payload(120)])
    check("RELEASE_SECURITY.json for another sequence → refused (review per release)", refused_with(wrong, "is for sequence"))
    none_after = run(None, 121, [payload(120, [entry(CVE, fixed=120, frm=100)])])
    check("no security block after a release with open entries → refused", none_after != [])
    check("no security block after releases without one → allowed", run(None, 121, [payload(120, security=False)]) == [])
    ten_a = [f"GHSA-a{i}-xxxx-xxxx" for i in range(9)]
    ten_b = [f"GHSA-b{i}-xxxx-xxxx" for i in range(9)]
    union = run(spec(121, [entry("CVE-2026-77777", ten_a, fixed=121), entry("CVE-2026-77777", ten_b, fixed=121)]),
                121, [payload(120)])
    check("two 10-ID entries overlapping in one ID (19-ID union) → refused, never truncated", refused_with(union, "after the transitive merge"))
    chain = run(spec(121, [entry("CVE-2026-1", ["GHSA-ab-xxxx-xxxx"], fixed=121), entry("GHSA-ab-xxxx-xxxx", ["GHSA-bc-xxxx-xxxx"], fixed=121),
                            entry("GHSA-bc-xxxx-xxxx", fixed=121)]), 121, [payload(120)])
    check("chain A∩B, B∩C merged transitively (≤ 16) → allowed", chain == [], "; ".join(chain))
    intro = run(dict(spec(121), introduces=[{"id": "CVE-2026-2", "level": "recommended"}]), 121, [payload(120)])
    check("introduces entry not in cumulative → refused", refused_with(intro, "not in cumulative"))
    ctrl = run(dict(spec(121), summary="bad\u0007summary"), 121, [payload(120)])
    check("summary with control characters → refused", refused_with(ctrl, "control characters"))


def deb(eco="deb", **ident):
    base = {"distro": "ubuntu", "release": "noble", "arch": "arm64", "sourcePackage": "ffmpeg"} if eco == "deb" else ident
    return base


def comp(minimum, advisories=("USN-1234-1",), **kw):
    c = {"ecosystem": "deb", "identity": deb(), "minimumSafe": minimum, "advisories": list(advisories), "level": "recommended"}
    c.update(kw)
    return c


def components():
    base = [payload(120, components=[comp("7:6.1.1-3ubuntu5.2")])]
    check("components: superseded forward (higher minimumSafe, superset advisories) → allowed",
          run(spec(121, components=[comp("7:6.1.1-3ubuntu5.10", ("USN-1234-1", "CVE-2026-9"))]), 121, base) == [])
    cases = {
        "entry dropped": spec(121, components=[]),
        "minimumSafe lowered": spec(121, components=[comp("7:6.1.1-3ubuntu5.1")]),
        "minimumSafe unknown (unparseable)": spec(121, components=[comp("not a version!")]),
        "advisory set shrunk": spec(121, components=[comp("7:6.1.1-3ubuntu5.2", ("CVE-2026-9",))]),
        "more than 16 IDs": spec(121, components=[comp("7:6.1.1-3ubuntu5.2", [f"CVE-2026-{1000 + i}" for i in range(17)])]),
    }
    for label, s in cases.items():
        r = run(s, 121, base)
        check(f"components: {label} → refused", r != [], "allowed")
    many = [comp("1.0", identity={"distro": "ubuntu", "release": "noble", "arch": "arm64", "sourcePackage": f"p{i}"}) for i in range(65)]
    check("components: 65th identity → refused (owner decides)", refused_with(run(spec(121, components=many), 121, [payload(120)]), "more than 64"))
    gone = [payload(119, components=[comp("7:6.1.1-3ubuntu5.2")]), payload(120, components=[])]
    check("components: an identity reappearing after an absence → refused",
          refused_with(run(spec(121, components=[comp("7:6.1.1-3ubuntu5.2")]), 121, gone), "reappears"))
    v = rs.compare_versions
    check("deb version order: ~ sorts first, revisions numeric, epochs win",
          v("deb", "1.0~rc1", "1.0") == -1 and v("deb", "1.0-3ubuntu5.10", "1.0-3ubuntu5.2") == 1 and v("deb", "1:0.1", "9.9") == 1)


def parity_refusals():
    """Round-1 R2: inputs the client would mark unknown are refused here."""
    hist = [payload(136)]
    base = dict(schema=1, forSequence=137, cumulative=[], securityFloor={"recommended": 0, "critical": 0},
                aliasLookup="skipped: offline review fixture")
    e = dict(id="CVE-2026-1000", aliases=[], level="recommended", affectsFromSequence=101, fixedInSequence=137)
    intro = [dict(id="CVE-2026-1000", level="recommended", aliases=[f"ADV-{p}{i}" for i in range(9)]) for p in ("A", "B")]
    cases = {
        "introduces merging to 19 IDs": dict(base, cumulative=[e], introduces=intro),
        "65 raw aliases (deduplicated to 1)": dict(base, cumulative=[dict(e, aliases=["CVE-2026-1000"] * 65)]),
        "component identity value not a string": dict(base, componentAdvisories=[dict(ecosystem="npm", identity={"package": 123},
                                                                                       minimumSafe="1.0.0", advisories=["CVE-2026-1000"], level="recommended")]),
        "component minimumSafe of 129 bytes": dict(base, componentAdvisories=[dict(ecosystem="npm", identity={"package": "x"},
                                                                                    minimumSafe="1" * 129, advisories=["CVE-2026-1000"], level="recommended")]),
        "component identity value over 512 bytes": dict(base, componentAdvisories=[dict(ecosystem="npm", identity={"package": "p" * 513},
                                                                                         minimumSafe="1.0.0", advisories=["CVE-2026-1000"], level="recommended")]),
    }
    for label, c in cases.items():
        check(f"R2 parity: {label} → refused (the client would mark it unknown)", run(c, 137, hist) != [])
    valid = dict(base, cumulative=[e])
    nulls = {
        "summary: null": dict(valid, summary=None),
        "introduces component: null": dict(valid, introduces=[dict(id="CVE-2026-1000", level="recommended", component=None)]),
        "componentAdvisories: null": dict(valid, componentAdvisories=None),
        "aliases: null": dict(base, cumulative=[dict(e, aliases=None)]),
    }
    for label, c in nulls.items():
        check(f"R2 (round 2) parity: present-but-null {label} → refused", run(c, 137, hist) != [])
    check("R2 (round 2): the same candidate without the null field → allowed", run(valid, 137, hist) == [])
    brew = dict(base, componentAdvisories=[dict(ecosystem="brew", identity={"tap": "homebrew/core", "formula": "ffmpeg", "versionScheme": 0},
                                                minimumSafe="7.1.1_2", advisories=["CVE-2026-1000"], level="recommended")])
    check("R2 parity: brew versionScheme as an integer → allowed (the client accepts it)", run(brew, 137, hist) == [])


def history_validation():
    bad = payload(140)
    bad["platforms"]["linux-x64"]["url"] = "https://evil.invalid/x.tar.gz"
    check("fetch-history validation: a payload pointing outside the pinned location → problems",
          rs.validate_payload(bad, "o/r", "briglia-cli", "v0.3.140") != [])
    check("fetch-history validation: a version different from the tag → problems",
          rs.validate_payload(payload(140), "o/r", "briglia-cli", "v0.3.141") != [])
    for label, mutate in (("schema: true", lambda p: p.__setitem__("schema", True)),
                          ("published 2026-99-99", lambda p: p.__setitem__("published", "2026-99-99T00:00:00Z")),
                          ("published in the future", lambda p: p.__setitem__("published", "2099-01-01T00:00:00Z")),
                          ("sequence 2**80", lambda p: p.__setitem__("sequence", 2 ** 80))):
        q = payload(140)
        mutate(q)
        check(f"fetch-history validation (client parity): {label} → problems", rs.validate_payload(q, "o/r", "briglia-cli", "v0.3.140") != [])
    expired = payload(140)
    expired["expires"] = "2020-01-01T00:00:00Z"
    check("fetch-history validation: expiry is exempt for historical reads",
          rs.validate_payload(expired, "o/r", "briglia-cli", "v0.3.140") == [])


def predecessor():
    # 137 and 138 published; candidate 139 must compare against 138 even if
    # GitHub's `latest` still pointed at 137.
    hist = [payload(137, [entry(CVE, fixed=137)]), payload(138, [], floor_r=137)]
    reasons = run(spec(139, [entry(CVE, fixed=137)], floor_r=137), 139, hist)
    check("predecessor: candidate 139 compared against published 138 (re-adding 138's retired fix is refused)",
          refused_with(reasons, "already covered"), "; ".join(reasons))


# ------------------------------------------------- fetch-history (signed fake)

def openssl():
    out = subprocess.run(["bash", "-c", f". {ROOT}/.github/scripts/openssl-resolve.sh && resolve_openssl && echo $OPENSSL"],
                         capture_output=True, text=True)
    return out.stdout.strip().splitlines()[-1] if out.returncode == 0 and out.stdout.strip() else None


def fetch_history_test():
    ossl = openssl()
    if not ossl:
        check("fetch-history: openssl with Ed25519 available", False, "no usable openssl")
        return
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        key, pem = tmp / "k.pem", tmp / "pub.pem"
        subprocess.run([ossl, "genpkey", "-algorithm", "ed25519", "-out", key], check=True, capture_output=True)
        subprocess.run([ossl, "pkey", "-in", key, "-pubout", "-out", pem], check=True, capture_output=True)
        der = subprocess.run([ossl, "pkey", "-pubin", "-in", pem, "-outform", "DER"], check=True, capture_output=True).stdout
        import hashlib, base64
        fp = hashlib.sha256(der[-32:]).hexdigest()[:16]
        key_id = f"briglia-cli-release-v1-{fp}"

        def envelope(p, tamper=False):
            body = json.dumps(p, sort_keys=True).encode()
            inp = tmp / "in"
            inp.write_bytes(b"ada-release-envelope-v1\0briglia-cli\0" + key_id.encode() + b"\0" + body)
            sig = subprocess.run([ossl, "pkeyutl", "-sign", "-rawin", "-inkey", key, "-in", inp], check=True, capture_output=True).stdout
            if tamper:
                body = body.replace(b'"sequence":', b'"sequence": ')
            return json.dumps({"format": "ada-release-envelope-v1", "channel": "briglia-cli", "keyId": key_id,
                               "payload": base64.b64encode(body).decode(), "signature": base64.b64encode(sig).decode()}).encode()

        old_channel = json.loads(envelope(payload(58)))
        old_channel["channel"] = "ada-cli"
        files = {"/e/58": json.dumps(old_channel).encode(),
                 "/e/137": envelope(payload(137)), "/e/138": envelope(payload(138)),
                 "/e/139": envelope(payload(139)), "/e/140": envelope(payload(140))}
        hits = []

        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                hits.append(self.path)
                base = f"http://127.0.0.1:{self.server.server_port}"
                if self.path.startswith("/repos/o/r/releases"):
                    from urllib.parse import parse_qs, urlparse
                    page = int(parse_qs(urlparse(self.path).query)["page"][0])
                    rels = [
                        {"tag_name": "v0.3.137", "draft": False, "prerelease": False, "assets": [{"name": "manifest.sig.json", "browser_download_url": base + "/e/137"}]},
                        {"tag_name": "v0.3.138", "draft": False, "prerelease": False, "assets": [{"name": "manifest.sig.json", "browser_download_url": base + "/e/138"}]},
                        {"tag_name": "v0.3.139", "draft": True, "prerelease": False, "assets": [{"name": "manifest.sig.json", "browser_download_url": base + "/e/139"}]},
                        {"tag_name": "v0.3.140", "draft": False, "prerelease": True, "assets": [{"name": "manifest.sig.json", "browser_download_url": base + "/e/140"}]},
                        {"tag_name": "v0.1.50", "draft": False, "prerelease": False, "assets": []},
                        {"tag_name": "v0.1.58", "draft": False, "prerelease": False, "assets": [{"name": "manifest.sig.json", "browser_download_url": base + "/e/58"}]},
                    ] if page == 1 else []
                    data = json.dumps(rels).encode()
                elif self.path in files:
                    data = files[self.path]
                else:
                    self.send_response(404); self.end_headers(); return
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        srv = http.server.HTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            out = tmp / "hist"
            out.mkdir()
            got = rs.fetch_history("o/r", str(pem), "briglia-cli", str(out), f"http://127.0.0.1:{srv.server_port}",
                                   str(ROOT / ".github/scripts/verify-envelope.sh"))
            seqs = sorted(p["sequence"] for p in got)
            check("fetch-history: only published releases (drafts, prereleases, pre-rename v0.1.x on the old channel skipped), all verified",
                  seqs == [137, 138], f"{seqs}")
            check("fetch-history: never asks for the `latest` pointer", not any("latest" in h for h in hits), f"{hits}")
            # The publish job asks this again: `latest` alone doesn't show a withdrawn release above it.
            for ours, rc in ((139, 0), (138, 1), (137, 1)):
                with contextlib.redirect_stdout(io.StringIO()) as said:
                    got = rs.main(["fetch-history", "--repo", "o/r", "--pubkey", str(pem), "--out", str(out), "--above", str(ours),
                                   "--api-base", f"http://127.0.0.1:{srv.server_port}"])
                check(f"fetch-history --above {ours} with 138 published → {'refused' if rc else 'allowed'}",
                      got == rc and ("highest one ever published" in said.getvalue()) == bool(rc), said.getvalue())
            files["/e/138"] = envelope(payload(138), tamper=True)
            try:
                rs.fetch_history("o/r", str(pem), "briglia-cli", str(out), f"http://127.0.0.1:{srv.server_port}",
                                 str(ROOT / ".github/scripts/verify-envelope.sh"))
                check("fetch-history: a published release that does not verify → refused", False)
            except rs.Refused:
                check("fetch-history: a published release that does not verify → refused", True)
        finally:
            srv.shutdown()


def emit_fragment():
    with tempfile.TemporaryDirectory() as tmp:
        f = Path(tmp) / "RELEASE_SECURITY.json"
        f.write_text(json.dumps(spec(121, [entry(CVE, fixed=121)], floor_r=110, summary="TLS fix", aliasLookup="skipped: x")))
        out = Path(tmp) / "frag.json"
        rc = rs.main(["emit", "--file", str(f), "--sequence", "121", "--out", str(out)])
        frag = json.loads(out.read_text())
        check("emit: fragment carries security (not forSequence/aliasLookup)",
              rc == 0 and set(frag) == {"security"} and "aliasLookup" not in frag["security"] and frag["security"]["summary"] == "TLS fix")
        rc2 = rs.main(["emit", "--file", str(f), "--sequence", "122", "--out", str(out)])
        check("emit: file for another sequence → refused", rc2 == 1)
        absent = rs.main(["emit", "--file", str(Path(tmp) / "none.json"), "--sequence", "121", "--out", str(out)])
        check("emit: no RELEASE_SECURITY.json → empty fragment (no security block)", absent == 0 and json.loads(out.read_text()) == {})
        # build-manifest.sh merges the fragment.
        out.write_text(json.dumps({"security": spec(121)["cumulative"] and {} or {"cumulative": [], "securityFloor": {"recommended": 0, "critical": 0}}}))
        dist = Path(tmp) / "dist"
        dist.mkdir()
        (dist / "briglia-linux-x64.tar.gz").write_bytes(b"x")
        env = dict(os.environ, SECURITY_FRAGMENT=str(out), PUBLISHED_AT="2026-10-23T00:00:00Z")
        res = subprocess.run(["bash", str(ROOT / ".github/scripts/build-manifest.sh"), "0.3.121", "121", str(Path(tmp) / "m.json")],
                             cwd=tmp, env=env, capture_output=True, text=True)
        m = json.loads((Path(tmp) / "m.json").read_text()) if res.returncode == 0 else {}
        check("build-manifest.sh adds the fragment's security block to the signed manifest",
              res.returncode == 0 and "security" in m and m["sequence"] == 121, res.stdout + res.stderr)
        check("build-manifest.sh: without autoWaitHours the manifest names no wait", "autoWaitHours" not in m)
        # A shorter wait before the automatic update: signed, and only with a security fix.
        fix = {"introduces": [{"id": CVE, "level": "recommended"}]}
        urgent = spec(121, [entry(CVE, fixed=121)], autoWaitHours=4, **fix)
        f.write_text(json.dumps(urgent))
        rc3 = rs.main(["emit", "--file", str(f), "--sequence", "121", "--out", str(out)])
        res = subprocess.run(["bash", str(ROOT / ".github/scripts/build-manifest.sh"), "0.3.121", "121", str(Path(tmp) / "m3.json")],
                             cwd=tmp, env=env, capture_output=True, text=True)
        m = json.loads((Path(tmp) / "m3.json").read_text()) if res.returncode == 0 else {}
        check("autoWaitHours 4 with a security fix → in the signed manifest", rc3 == 0 and m.get("autoWaitHours") == 4, res.stdout + res.stderr)
        check("autoWaitHours 4 with a security fix → authorized", run(urgent, 121, [payload(120)]) == [])
        for label, bad_spec in {
            "4 without a security fix": spec(121, autoWaitHours=4),
            "4 for a problem an earlier release fixed": spec(121, [entry(CVE, fixed=119)], autoWaitHours=4, **fix),
            "4 for a problem named twice, once as fixed earlier":
                spec(121, [entry(CVE, fixed=119), entry(CVE, [GHSA], fixed=121)], autoWaitHours=4, **fix),
            "4 for an earlier fix that only the introduces list ties to the new name":
                spec(121, [entry(CVE, fixed=119), entry(GHSA, fixed=121)], autoWaitHours=4,
                     introduces=[{"id": CVE, "aliases": [GHSA], "level": "recommended"}]),
            "3 (below the shortest)": dict(urgent, autoWaitHours=3),
            "721 (above the longest)": dict(urgent, autoWaitHours=721),
            "a string": dict(urgent, autoWaitHours="4"),
            "true": dict(urgent, autoWaitHours=True),
            "null": dict(urgent, autoWaitHours=None),
        }.items():
            f.write_text(json.dumps(bad_spec))
            check(f"autoWaitHours {label} → refused, nothing emitted",
                  refused_with(run(bad_spec, 121, [payload(120)]), "autoWaitHours")
                  and rs.main(["emit", "--file", str(f), "--sequence", "121", "--out", str(out)]) == 1)
        before = [payload(119, [entry(CVE, fixed=119)]), payload(120, [entry(CVE, fixed=119)])]
        check("autoWaitHours 4 for a problem an earlier release said it fixed, now said to be fixed here → refused",
              refused_with(run(urgent, 121, before), "autoWaitHours"))
        # An earlier release tied both names together in its introduces list only.
        tied = payload(120, [entry(GHSA, fixed=119)])
        tied["security"]["introduces"] = [{"id": GHSA, "aliases": [CVE], "level": "recommended"}]
        check("autoWaitHours 4 for another name of a problem an earlier release fixed → refused",
              refused_with(run(urgent, 121, [tied]), "autoWaitHours"))
        # The old name stands only in an earlier introduces list, and only the advisory service ties the new one to it.
        fixed = [entry(CVE, fixed=120)]
        named = payload(120, fixed)
        named["security"]["introduces"] = [{"id": CVE, "aliases": [GHSA], "level": "recommended"}]
        renamed = spec(121, fixed + [entry("GHSA-qqqq-qqqq-qqqq", fixed=121)], autoWaitHours=4,
                       introduces=[{"id": "GHSA-qqqq-qqqq-qqqq", "level": "recommended"}])
        found = run(renamed, 121, [named], lookup=lambda ids, base: {GHSA.upper()})
        check("autoWaitHours 4 for a new name that only the advisory service ties to an earlier fix → refused",
              refused_with(found, "OSV aliases"), "; ".join(found))
        check("…and without that tie → allowed", run(renamed, 121, [named], lookup=lambda ids, base: set()) == [])
        ordinary = {k: v for k, v in urgent.items() if k != "autoWaitHours"}
        check("…while the same correction with the normal wait → allowed", run(ordinary, 121, before) == [], str(run(ordinary, 121, before)))
        check("autoWaitHours 168 (longer than normal) needs no security fix", run(spec(121, autoWaitHours=168), 121, [payload(120)]) == [])
        # After a withdrawal `latest` points below the highest release. Its sequence stays taken.
        for seq in (120, 119):
            check(f"sequence {seq} after 120 was published (and withdrawn) → refused",
                  refused_with(run(spec(seq), seq, [payload(118), payload(120)]), "highest one ever published"))
        # Signed when 120 was the newest, published only after 121 came out with another fix or a higher floor.
        signed = spec(122)
        check("a release signed before another one came out is allowed then", run(signed, 122, [payload(120)]) == [], str(run(signed, 122, [payload(120)])))
        check("…and refused once the other one has named a fix it doesn't know",
              refused_with(run(signed, 122, [payload(120), payload(121, [entry(CVE, fixed=121)])]), "dropped"))
        out.write_text(json.dumps({"autoTarget": 1}))
        bad = subprocess.run(["bash", str(ROOT / ".github/scripts/build-manifest.sh"), "0.3.121", "121", str(Path(tmp) / "m2.json")],
                             cwd=tmp, env=env, capture_output=True, text=True)
        check("build-manifest.sh refuses a fragment with other keys (no autoTarget/rollback emitted)", bad.returncode != 0)


def publish_job():
    text = (ROOT / ".github/workflows/release-signed.yml").read_text()
    job = text[text.index("\n  publish:\n"):text.index("\n  verify-production:\n")]
    steps = [job.find("check-supersession.sh"), job.find('--out "$HISTORY" --above "$SEQUENCE"'),
             job.find('--file RELEASE_SECURITY.json --sequence "$SEQUENCE" --history "$HISTORY"'), job.find("run: ./.github/scripts/publish-release.sh")]
    check("the publish job makes the whole authorization again, on every release published by then, before it publishes",
          -1 not in steps and steps == sorted(steps), f"{steps}")


def main():
    publish_job()
    reintroduction()
    alias_lint()
    item7()
    components()
    parity_refusals()
    history_validation()
    predecessor()
    emit_fragment()
    fetch_history_test()
    print(f"\n{'ALL' if failed == 0 else 'FAILED:'} {passed if failed == 0 else failed} RELEASE SECURITY CHECKS {'PASSED' if failed == 0 else f'of {passed + failed}'}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
