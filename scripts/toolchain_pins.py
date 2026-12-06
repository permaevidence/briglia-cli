#!/usr/bin/env python3
"""Pins of the private toolchain (plan §5.1, §5.2; milestone M1c).

`packs/packs.json` is the source of truth. This script turns it into
`TelegramConcierge/Services/ToolPacks/PackPins.generated.swift`, the table
every Briglia binary compiles in (only that compiled table is read at run
time), and records what a pin needs from upstream downloads.

  toolchain_pins.py --generate          write the Swift file
  toolchain_pins.py --check             CI: fail when the Swift file differs
                                        from what --generate would write, or
                                        when a pin is not fully recorded
  toolchain_pins.py --bump <pack> [--cache DIR] [--allow-tofu]
                                        download every artifact of <pack>,
                                        cross-check it with its upstream
                                        value, then record sha256, size,
                                        members, installedBytes, peakBytes
  toolchain_pins.py --self-test         offline checks of this script

Rules kept here, not by hand:
- digests use the canonical JSON of the Swift side (sorted keys, no
  whitespace, ensure_ascii=False), so the generated file carries the
  digests Python computed and the Swift selftest compares them;
- an artifact is recorded only when its SHA-256 matches an independent
  upstream value (GitHub asset digest, a published `.sha256`, `SHA256SUMS`);
  `upstream: none` (fonts, Chrome for Testing) needs `--allow-tofu` and is
  disclosed as trust on first fetch (§5.2);
- members follow the installer's extract map exactly (PackExtractRule):
  a `from` ending in `/` maps a folder's contents, otherwise one member.
"""
import argparse
import base64
import hashlib
import io
import json
import os
import sys
import tarfile
import tempfile
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "packs" / "packs.json"
OUT = ROOT / "TelegramConcierge" / "Services" / "ToolPacks" / "PackPins.generated.swift"
PLATFORMS = ["macos-arm64", "linux-x64", "linux-arm64"]
PROVIDERS = {"private", "distro", "unsupported"}
KINDS = {"tar.gz", "zip", "dmg", "deb-tarball", "wheel"}
# The python pack (plan §4.2, M2): per platform, the uv target, the
# platform tags pip on that platform accepts (best first, as pip ranks them),
# and the ceiling those tags stop at (macOS 14 is Briglia's floor; glibc
# 2.28 is below every supported Linux, M0 report §4).
PY_TRIPLES = {
    "macos-arm64": {"uv": "aarch64-apple-darwin", "macos": "14.0"},
    "linux-arm64": {"uv": "aarch64-manylinux_2_28"},
    "linux-x64": {"uv": "x86_64-manylinux_2_28"},
}
PY_MINOR = 14
LOCK_MAGIC = "# briglia-python-pack-lock v1"
RESERVED = {"pinned", "derived", "reservations", "tmp", "macapps"}


def die(msg):
    print(f"✖ {msg}", file=sys.stderr)
    sys.exit(1)


def canonical(v):
    return json.dumps(v, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def sha256_hex(b):
    return hashlib.sha256(b).hexdigest()


def valid_id(s):
    return (isinstance(s, str) and 0 < len(s) <= 40 and s[0].islower() and s[0].isascii() and s not in RESERVED
            and all(c.isascii() and (c.islower() or c.isdigit() or c == "-") for c in s))


def valid_version(s):
    ok = set("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ._+")
    return isinstance(s, str) and 0 < len(s) <= 40 and s[0].isalnum() and all(c in ok for c in s)


def safe_relative(p):
    return bool(p) and not p.startswith("/") and all(part not in ("", ".", "..") for part in p.split("/"))


# MARK: identity (PackPin.identityDigest and PackPinTable.digest)

def pin_digest(pack, platform):
    pp = pack["platforms"][platform]
    obj = {
        "pack": pack["id"], "version": pack["version"], "triple": platform, "recipe": pp.get("recipe", 1),
        "artifacts": [{"sha256": a["sha256"], "kind": a["kind"], "extract": [{"from": e["from"], "to": e["to"]} for e in a["extract"]]}
                      for a in pp.get("artifacts", [])],
    }
    if pp.get("lockSha256"):
        obj["lockSha256"] = pp["lockSha256"]
    if pp.get("generated"):
        obj["generated"] = [{"path": g["path"], "sha256": sha256_hex(generated_text(g).encode("utf-8"))} for g in pp["generated"]]
    return sha256_hex(canonical(obj).encode("utf-8"))


def generated_text(g):
    """The text of a Briglia-written payload file (M3: fonts.conf): kept in
    the repository beside packs.json, compiled into the pin."""
    return (ROOT / g["file"]).read_text(encoding="utf-8")


def table_digest(packs):
    entries = []
    for pack in sorted(packs, key=lambda p: p["id"]):
        plats = {}
        for p in PLATFORMS:
            pp = pack["platforms"].get(p)
            if pp is None:
                continue
            o = {"provider": pp["provider"],
                 "acceptsPrevious": [{"version": x["version"], "digest": x["digest"]} for x in pp.get("acceptsPrevious", [])]}
            if pp["provider"] == "private":
                o["digest"] = pin_digest(pack, p)
            if pp.get("distroBinaries"):
                o["distroBinaries"] = list(pp["distroBinaries"])
            if pp.get("commands"):
                o["commands"] = [command_digest_entry(c) for c in pp["commands"]]
            plats[p] = o
        entries.append({"id": pack["id"], "version": pack["version"], "dependsOn": list(pack.get("dependsOn", [])), "platforms": plats})
    return sha256_hex(canonical({"format": 1, "pins": entries}).encode("utf-8"))


def command_digest_entry(c):
    """One command as PackPinTable.digest spells it: `envDefault` (set only
    when the variable is unset) appears only when non-empty."""
    o = {"name": c["name"], "member": c["member"], "env": dict(c.get("env", {}))}
    if c.get("envDefault"):
        o["envDefault"] = dict(c["envDefault"])
    return o


# MARK: validation

def validate(src, need_recorded):
    problems = []
    packs = src.get("packs")
    if src.get("format") != 1 or not isinstance(packs, list):
        return ["packs.json must have format 1 and a packs list"]
    ids = [p.get("id") for p in packs]
    if len(set(ids)) != len(ids):
        problems.append("duplicate pack ids")
    for pack in packs:
        pid = pack.get("id")
        if not valid_id(pid):
            problems.append(f"invalid pack id {pid!r}")
            continue
        if not valid_version(pack.get("version")):
            problems.append(f"{pid}: invalid version")
        for d in pack.get("dependsOn", []):
            if d not in ids:
                problems.append(f"{pid}: dependsOn {d} is not a pack")
        if set(pack.get("names", {})) != {"en", "it"}:
            problems.append(f"{pid}: names need exactly en and it")
        if pack.get("layer") not in ("infra", "setup", "onDemand"):
            problems.append(f"{pid}: layer must be infra, setup or onDemand")
        if pack.get("scope") not in ("load", "render"):
            problems.append(f"{pid}: scope must be load or render")
        if pack.get("exposure") not in ("untrusted-input", "briglia-output"):
            problems.append(f"{pid}: exposure must be untrusted-input or briglia-output")
        sig = pack.get("signature")
        if sig is not None:
            if not isinstance(sig, dict) or not valid_team_id(sig.get("teamId")) or not sig.get("platforms") \
                    or any(p != "macos-arm64" for p in sig.get("platforms", [])):
                problems.append(f"{pid}: signature needs a 10-character teamId and macos-arm64 as its only platform")
        bc = pack.get("buildConfiguration")
        if bc is not None:
            if not isinstance(bc, dict) or not bc.get("forbid") or not all(isinstance(x, str) and x.startswith("--") for x in bc.get("forbid", []) + bc.get("require", [])):
                problems.append(f"{pid}: buildConfiguration needs forbid (and optional require) lists of configure flags")
        plats = pack.get("platforms", {})
        if set(plats) - set(PLATFORMS):
            problems.append(f"{pid}: unknown platform {sorted(set(plats) - set(PLATFORMS))}")
        names_seen = set()
        for p, pp in plats.items():
            prov = pp.get("provider")
            if prov not in PROVIDERS:
                problems.append(f"{pid}/{p}: provider must be private, distro or unsupported")
                continue
            for c in pp.get("commands", []):
                n, m = c.get("name", ""), c.get("member", "")
                if not n or "/" in n or n.startswith(".") or not all(ch.isalnum() or ch in "-_.+" for ch in n):
                    problems.append(f"{pid}/{p}: command name {n!r} is not a plain file name")
                if not safe_relative(m):
                    problems.append(f"{pid}/{p}: command member {m!r} is not a safe relative path")
                if n in names_seen and p == "macos-arm64":
                    problems.append(f"{pid}: command {n} listed twice")
                names_seen.add(n)
                for k in list(c.get("env", {})) + list(c.get("envDefault", {})):
                    if not k.replace("_", "").isalnum() or not k.isupper():
                        problems.append(f"{pid}/{p}: environment name {k!r}")
                if set(c.get("env", {})) & set(c.get("envDefault", {})):
                    problems.append(f"{pid}/{p}: command {n} sets a variable both always and only-when-unset")
            if prov != "private":
                if pp.get("artifacts") or pp.get("commands"):
                    problems.append(f"{pid}/{p}: only private providers carry artifacts or commands")
                continue
            arts = pp.get("artifacts", [])
            if not arts:
                problems.append(f"{pid}/{p}: a private pin needs artifacts")
            gen_paths = set()
            for g in pp.get("generated", []):
                gp = g.get("path", "")
                if not gp or "/" in gp or gp.startswith(".") or not all(ch.isalnum() or ch in "-_.+" for ch in gp) or gp in gen_paths:
                    problems.append(f"{pid}/{p}: generated file {gp!r} must be one plain top-level name")
                gen_paths.add(gp)
                gf = g.get("file", "")
                if not safe_relative(gf) or not (ROOT / gf).is_file():
                    problems.append(f"{pid}/{p}: generated file source {gf!r} is missing")
                elif need_recorded:
                    m = next((x for x in pp.get("members", []) if x["path"] == gp), None)
                    data = (ROOT / gf).read_bytes()
                    if m is None or m.get("type") != "file" or m.get("sha256") != sha256_hex(data) or m.get("size") != len(data):
                        problems.append(f"{pid}/{p}: generated file {gp} differs from its recorded member (run --bump {pid})")
            if sig is not None and p in sig.get("platforms", []) and need_recorded:
                for a in arts:
                    if sig.get("teamId", "?") not in (a.get("signatureCheck") or ""):
                        problems.append(f"{pid}/{p}: artifact {a.get('name')} has no recorded Developer ID check (run --bump {pid} on a Mac)")
            if bc is not None and need_recorded and any(not a.get("buildConfigurationCheck") for a in arts):
                problems.append(f"{pid}/{p}: the build configuration was not checked (run --bump {pid})")
            for a in arts:
                if a.get("kind") not in KINDS:
                    problems.append(f"{pid}/{p}: artifact kind {a.get('kind')!r}")
                if not a.get("urls") or any(not u.startswith("https://") for u in a["urls"]):
                    problems.append(f"{pid}/{p}: artifact addresses must be https")
                if a.get("kind") == "wheel":
                    # A wheel is handed to pip as a file, never extracted:
                    # no extract map, a plain wheel file name, and a lock.
                    if a.get("extract"):
                        problems.append(f"{pid}/{p}: wheel {a.get('name')} must not have an extract map")
                    if not wheel_name_ok(a.get("name", "")):
                        problems.append(f"{pid}/{p}: {a.get('name')!r} is not a plain wheel file name")
                    if not pp.get("lockFile"):
                        problems.append(f"{pid}/{p}: wheels need a lock (lockFile)")
                elif not a.get("extract"):
                    problems.append(f"{pid}/{p}: artifact {a.get('name')} has no extract map")
                if need_recorded and (len(a.get("sha256", "")) != 64 or not a.get("size") or not a.get("upstreamCheck")):
                    problems.append(f"{pid}/{p}: artifact {a.get('name')} is not recorded (run --bump {pid})")
            if pp.get("lockFile") or pp.get("lockSha256"):
                problems += lock_problems(pid, p, pp, need_recorded)
            if need_recorded:
                if not pp.get("installedBytes") or not pp.get("peakBytes"):
                    problems.append(f"{pid}/{p}: sizes not recorded (run --bump {pid})")
                if not pp.get("members") and pid != "python":
                    problems.append(f"{pid}/{p}: members not recorded (run --bump {pid})")
                members = {m["path"]: m for m in pp.get("members", [])}
                for c in pp.get("commands", []):
                    m = members.get(c["member"])
                    if pid != "python" and (m is None or m["type"] != "file"):
                        problems.append(f"{pid}/{p}: command {c['name']} names {c['member']}, which is not a file member")
    return problems


def valid_team_id(t):
    return isinstance(t, str) and len(t) == 10 and all(c.isascii() and (c.isupper() or c.isdigit()) for c in t)


def wheel_name_ok(name):
    parts = name[:-4].split("-") if name.endswith(".whl") else []
    return (len(parts) in (5, 6) and all(parts) and "/" not in name and not name.startswith(".")
            and all(c.isascii() and (c.isalnum() or c in "._+-!") for c in name))


def parse_lock(text):
    """[(normalised name, version, sha256)] of a pack lock; raises ValueError."""
    lines = text.split("\n")
    if not lines or lines[0] != LOCK_MAGIC:
        raise ValueError("the lock does not start with " + LOCK_MAGIC)
    out = []
    for line in lines[1:]:
        if not line or line.startswith("#"):
            continue
        parts = line.split(" ")
        if len(parts) != 2 or "==" not in parts[0] or not parts[1].startswith("--hash=sha256:"):
            raise ValueError(f"lock line {line!r} is not `name==version --hash=sha256:<hex>`")
        name, version = parts[0].split("==", 1)
        h = parts[1][len("--hash=sha256:"):]
        if len(h) != 64 or any(c not in "0123456789abcdef" for c in h) or not name or not version:
            raise ValueError(f"lock line {line!r} is malformed")
        out.append((norm_name(name), version, h))
    if len({n for n, _, _ in out}) != len(out):
        raise ValueError("the lock names a package twice")
    return out


def norm_name(n):
    import re
    return re.sub(r"[-_.]+", "-", n).lower()


def wheel_identity(name):
    """(normalised distribution name, version) of a wheel file name."""
    parts = name[:-4].split("-")
    return norm_name(parts[0]), parts[1]


def lock_text(pp):
    return (ROOT / pp["lockFile"]).read_text(encoding="utf-8")


def lock_problems(pid, p, pp, need_recorded):
    """The lock binds exactly the wheel artifacts: one line per wheel, the
    same name, version and SHA-256; its file hash is the recorded one."""
    out = []
    lf = pp.get("lockFile")
    if not lf or not safe_relative(lf) or not (ROOT / lf).is_file():
        return [f"{pid}/{p}: lockFile {lf!r} is missing"]
    text = lock_text(pp)
    if need_recorded and sha256_hex(text.encode("utf-8")) != pp.get("lockSha256"):
        out.append(f"{pid}/{p}: {lf} does not match its recorded lockSha256 (run --bump {pid})")
    try:
        rows = parse_lock(text)
    except ValueError as e:
        return out + [f"{pid}/{p}: {e}"]
    wheels = [a for a in pp.get("artifacts", []) if a.get("kind") == "wheel"]
    if need_recorded:
        want = sorted((wheel_identity(a["name"])[0], wheel_identity(a["name"])[1], a.get("sha256", "")) for a in wheels)
        if sorted(rows) != want:
            out.append(f"{pid}/{p}: the lock and the wheel artifacts disagree (run --bump {pid})")
    return out


# MARK: the generated Swift file

def swift_pin(pack):
    out = {
        "id": pack["id"], "version": pack["version"], "names": pack["names"], "licence": pack.get("licence", ""),
        "layer": pack["layer"], "scope": pack["scope"], "exposure": pack["exposure"], "dependsOn": list(pack.get("dependsOn", [])),
        "platforms": {},
    }
    if pack.get("selfTest"):
        st = pack["selfTest"]
        out["selfTest"] = {"timeoutSeconds": st["timeoutSeconds"],
                           "steps": [{"argv": s["argv"], "expectExit": s.get("expectExit", 0), "stdoutContains": s.get("stdoutContains", [])}
                                     for s in st["steps"]]}
    for p in PLATFORMS:
        pp = pack["platforms"].get(p)
        if pp is None:
            continue
        o = {
            "provider": pp["provider"], "installedBytes": pp.get("installedBytes", 0), "peakBytes": pp.get("peakBytes", 0),
            "recipe": pp.get("recipe", 1),
            "artifacts": [{"name": a["name"], "urls": a["urls"], "sha256": a["sha256"], "size": a["size"], "kind": a["kind"],
                           "extract": [{"from": e["from"], "to": e["to"]} for e in a["extract"]]} for a in pp.get("artifacts", [])],
            "members": [{k: v for k, v in m.items() if v is not None} for m in pp.get("members", [])],
            "distroBinaries": pp.get("distroBinaries", []),
            "acceptsPrevious": pp.get("acceptsPrevious", []),
            "commands": [swift_command(c) for c in pp.get("commands", [])],
        }
        if pp.get("lockSha256"):
            o["lockSha256"] = pp["lockSha256"]
        if pp.get("generated"):
            o["generated"] = [{"path": g["path"], "text": generated_text(g)} for g in pp["generated"]]
        if pp.get("lockFile"):
            # The lock itself is compiled in (§4.2): the installer re-hashes
            # this text against lockSha256 and passes only that copy to pip.
            o["lockText"] = lock_text(pp)
        out["platforms"][p] = o
    return out


def swift_command(c):
    o = {"name": c["name"], "member": c["member"], "env": c.get("env", {})}
    if c.get("envDefault"):
        o["envDefault"] = c["envDefault"]
    return o


def render(src):
    packs = src["packs"]
    pins = [swift_pin(p) for p in packs]
    body = canonical(pins)
    digests = {p["id"]: {pl: pin_digest(p, pl) for pl in PLATFORMS if p["platforms"].get(pl, {}).get("provider") == "private"} for p in packs}
    for text in (body, canonical(digests)):
        if '"##' in text:
            die("the pin JSON contains the sequence \"##, which the raw string literal cannot hold")
    return (
        "// Generated by scripts/toolchain_pins.py --generate from packs/packs.json.\n"
        "// Do not edit: CI runs `toolchain_pins.py --check` and fails on any difference.\n"
        "// (private toolchain plan §5.1: only this compiled table is read at run time)\n\n"
        "enum PackPinsGenerated {\n"
        f"    /// SHA-256 of `pinsJSON` (UTF-8), as the generator computed it.\n"
        f"    static let pinsSha256 = \"{sha256_hex(body.encode('utf-8'))}\"\n"
        f"    /// `PackPinTable.digest` of this table, as Python computed it.\n"
        f"    static let tableDigest = \"{table_digest(packs)}\"\n"
        f"    /// Every private pin's identity digest, as Python computed it.\n"
        f"    static let pinDigestsJSON = ##\"{canonical(digests)}\"##\n"
        f"    static let pinsJSON = ##\"{body}\"##\n"
        "}\n"
    )


# MARK: bump: downloads, upstream cross-check, members

def fetch(url, dest):
    if not url.startswith("https://"):
        die(f"refusing a non-https address {url}")
    req = urllib.request.Request(url, headers={"User-Agent": "briglia-toolchain-pins"})
    with urllib.request.urlopen(req, timeout=120) as r, open(dest, "wb") as f:
        while True:
            chunk = r.read(1 << 20)
            if not chunk:
                break
            f.write(chunk)


def github_digests(repo, tag):
    url = f"https://api.github.com/repos/{repo}/releases/tags/{tag}"
    req = urllib.request.Request(url, headers={"User-Agent": "briglia-toolchain-pins", "Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        rel = json.load(r)
    out = {}
    for a in rel.get("assets", []):
        d = a.get("digest") or ""
        if d.startswith("sha256:"):
            out[a["name"]] = d[len("sha256:"):]
    return out


def upstream_value(pack, artifact, cache):
    up = pack.get("upstream", {})
    kind = up.get("type")
    if kind == "github-digest":
        key = (up["repo"], up["tag"])
        if key not in cache:
            cache[key] = github_digests(*key)
        return cache[key].get(artifact["name"]), f"GitHub asset digest ({up['repo']} {up['tag']})"
    if kind == "sha256-file":
        tmp = tempfile.NamedTemporaryFile(delete=False)
        tmp.close()
        fetch(artifact["urls"][0] + ".sha256", tmp.name)
        text = Path(tmp.name).read_text().split()
        os.unlink(tmp.name)
        return (text[0].lower() if text else None), "published .sha256"
    if kind == "none":
        return None, "none published (trust on first fetch)"
    if kind == "gcs-md5":
        # Chrome for Testing publishes no hash; Google Cloud Storage answers
        # every object with `x-goog-hash: md5=<base64>` (plan §25.2, §31.2).
        return gcs_md5(artifact["urls"][0]), "Google Cloud Storage x-goog-hash MD5"
    die(f"{pack['id']}: unknown upstream type {kind!r}")


def gcs_md5(url):
    if not url.startswith("https://storage.googleapis.com/"):
        die(f"refusing a gcs-md5 check for an address outside storage.googleapis.com: {url}")
    req = urllib.request.Request(url, method="HEAD", headers={"User-Agent": "briglia-toolchain-pins"})
    with urllib.request.urlopen(req, timeout=60) as r:
        hashes = r.headers.get_all("x-goog-hash") or []
    for h in hashes:
        for part in h.split(","):
            k, _, v = part.strip().partition("=")
            if k == "md5" and v:
                return v
    return None


def md5_b64(blob):
    return base64.b64encode(hashlib.md5(blob).digest()).decode()


def upstream_decision(kind, expected, digest, how, allow_tofu, md5=None):
    """(accepted, what was checked). A declared independent value must be
    found and match; trust on first fetch only for `upstream: none` with
    --allow-tofu, and then it says so (never as a verified upstream value).
    `gcs-md5` compares Google's MD5 header with the download's MD5 (`md5`,
    base64) and, being MD5 only, still needs --allow-tofu: the SHA-256 pin is
    trusted on first fetch until a second network agrees (§5.2, §31.2)."""
    if kind == "gcs-md5":
        if expected is None:
            return False, f"no upstream value found ({how})"
        if md5 is None or expected != md5:
            return False, f"MD5 {md5} does not match the upstream value {expected} ({how})"
        if not allow_tofu:
            return False, f"the {how} matches, but MD5 alone does not pin the file; rerun with --allow-tofu after a second network agreed (§5.2)"
        return True, f"{how} matches; SHA-256 TRUSTED ON FIRST FETCH (needs a second network's agreement)"
    if kind != "none":
        if expected is None:
            return False, f"no upstream value found ({how}); --allow-tofu does not cover a missing declared value"
        if expected.lower() != digest:
            return False, f"SHA-256 {digest} does not match the upstream value {expected} ({how})"
        return True, how
    if not allow_tofu:
        return False, "no upstream value is published; rerun with --allow-tofu after a second network agreed (§5.2)"
    return True, "TRUST ON FIRST FETCH: no upstream value is published (needs a second network's agreement)"


class Entry:
    def __init__(self, path, kind, size=0, data=None, link=None):
        self.path, self.kind, self.size, self.data, self.link = path, kind, size, data, link


def list_archive(kind, blob):
    out = []
    if kind == "tar.gz":
        with tarfile.open(fileobj=io.BytesIO(blob), mode="r:gz") as t:
            for m in t.getmembers():
                name = m.name.rstrip("/")
                if m.isdir():
                    out.append(Entry(name, "dir"))
                elif m.issym():
                    out.append(Entry(name, "symlink", link=m.linkname))
                elif m.isfile():
                    out.append(Entry(name, "file", m.size, t.extractfile(m).read()))
                else:
                    die(f"member {m.name}: not a file, folder or link (the installer would refuse it)")
    elif kind == "zip":
        with zipfile.ZipFile(io.BytesIO(blob)) as z:
            for i in z.infolist():
                mode = (i.external_attr >> 16) & 0o170000
                name = i.filename.rstrip("/")
                if i.filename.endswith("/"):
                    out.append(Entry(name, "dir"))
                elif mode == 0o120000:
                    out.append(Entry(name, "symlink", link=z.read(i).decode()))
                else:
                    out.append(Entry(name, "file", i.file_size, z.read(i)))
    else:
        die(f"--bump does not handle {kind} artifacts yet (dmg/deb-tarball arrive with their packs)")
    return out


def destination(rule, member):
    """PackExtractRule.destination(of:)."""
    frm, to = rule["from"], rule["to"]
    if frm.endswith("/"):
        d = frm[:-1]
        if d == "":
            return member if to == "" else to + "/" + member
        if member == d:
            return to
        if not member.startswith(d + "/"):
            return None
        rest = member[len(d) + 1:]
        return rest if to == "" else to + "/" + rest
    return to if member == frm else None


def members_of(artifact, entries):
    placed = {}
    used = [False] * len(artifact["extract"])
    for e in entries:
        dest = None
        for i, rule in enumerate(artifact["extract"]):
            d = destination(rule, e.path)
            if d is None:
                continue
            if dest is not None:
                die(f"{e.path} is selected by two extract entries")
            dest, used[i] = d, True
        if dest is None or dest == "":
            continue
        if dest in placed:
            die(f"two members map to {dest}")
        placed[dest] = e
    for i, u in enumerate(used):
        if not u:
            die(f"extract entry {artifact['extract'][i]['from']} matches no member")
    members = {}
    for dest, e in placed.items():
        parts = dest.split("/")
        for k in range(1, len(parts)):
            members.setdefault("/".join(parts[:k]), {"path": "/".join(parts[:k]), "type": "dir"})
        if e.kind == "file":
            members[dest] = {"path": dest, "type": "file", "size": e.size, "sha256": sha256_hex(e.data)}
        elif e.kind == "dir":
            members.setdefault(dest, {"path": dest, "type": "dir"})
        else:
            members[dest] = {"path": dest, "type": "symlink", "linkTarget": e.link}
    return members


# MARK: pin-time checks of signed binaries (§4.6) and of ffmpeg's build (licensing review)

MACHO_MAGIC = (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xfe\xed\xfa\xcf", b"\xbe\xba\xfe\xca")


def is_binary(data):
    return data[:4] in MACHO_MAGIC or data[:4] == b"\x7fELF"


def team_requirement(team):
    return f'anchor apple generic and certificate leaf[subject.OU] = "{team}"'


def codesign_run(path, team):
    import subprocess
    r = subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", f"-R={team_requirement(team)}", path],
                       capture_output=True, text=True)
    return r.returncode, (r.stderr or r.stdout).strip()


def check_signatures(artifact, entries, team, run=None):
    """Every Mach-O member this artifact places must satisfy the Developer
    ID requirement for `team` (codesign --verify --strict --deep -R), and the
    same file must FAIL for a wrong team (a requirement that is not evaluated
    proves nothing). Returns the record string; dies otherwise."""
    run = run or codesign_run
    placed = [(d, e) for d, e in placed_entries(artifact, entries) if e.kind == "file" and is_binary(e.data)]
    if not placed:
        die(f"{artifact['name']}: no executable member to verify for Developer ID {team}")
    names = []
    with tempfile.TemporaryDirectory(prefix="toolchain-sig-") as tmp:
        for dest, e in placed:
            path = os.path.join(tmp, dest.replace("/", "_"))
            with open(path, "wb") as f:
                f.write(e.data)
            os.chmod(path, 0o755)
            rc, out = run(path, team)
            if rc != 0:
                die(f"{artifact['name']}: {dest} is not signed by Developer ID {team}: {out}")
            rc_bad, _ = run(path, "AAAAAAAAAA")
            if rc_bad == 0:
                die(f"{artifact['name']}: codesign accepted {dest} for a wrong team too; the check proves nothing")
            names.append(dest)
    return f"Developer ID {team}: codesign --verify --strict --deep -R passed, wrong-team control refused ({', '.join(names)})"


def build_configuration(data):
    """The one configure line a binary embeds (FFmpeg's FFMPEG_CONFIGURATION,
    read from the bytes; nothing is executed): printable runs starting with
    `--` that carry at least three `--enable-`/`--disable-` options. None
    when there is none; a ValueError when two different ones disagree."""
    import re
    found = set()
    for m in re.finditer(rb"[\x20-\x7e]{20,}", data):
        t = m.group(0)
        if t.startswith(b"--") and len(re.findall(rb"(?:^| )--(?:enable|disable)-", t)) >= 3:
            found.add(t.decode("ascii"))
    if len(found) > 1:
        raise ValueError(f"{len(found)} different configure lines")
    return found.pop() if found else None


def check_build_configuration(artifact, entries, rule):
    """Licensing review follow-up: the pinned ffmpeg is a GPL build and never
    `--enable-nonfree` (such a build may not be redistributed or used under
    the GPL). Every executable member must carry its configure line, with
    every `require` flag present and no `forbid` flag (nor a longer flag
    that starts with one) anywhere. Returns the record string; dies otherwise."""
    placed = [(d, e) for d, e in placed_entries(artifact, entries) if e.kind == "file" and is_binary(e.data)]
    if not placed:
        die(f"{artifact['name']}: no executable member whose build configuration could be checked")
    for dest, e in placed:
        try:
            line = build_configuration(e.data)
        except ValueError as err:
            die(f"{artifact['name']}: {dest}: the build configuration is ambiguous ({err})")
        if line is None:
            die(f"{artifact['name']}: {dest}: no build configuration found in the binary; refusing the pin")
        tokens = line.split()
        for f in rule.get("forbid", []):
            if any(t == f or t.startswith(f + "=") or t.startswith(f) for t in tokens):
                die(f"{artifact['name']}: {dest} was configured with {f}; refusing the pin")
        for f in rule.get("require", []):
            if f not in tokens:
                die(f"{artifact['name']}: {dest} was not configured with {f}; refusing the pin")
    return (f"configure line read from the binaries: {', '.join(rule.get('require', [])) or 'nothing'} present; "
            f"{', '.join(rule['forbid'])} absent ({', '.join(d for d, _ in placed)})")


def placed_entries(artifact, entries):
    """(destination, entry) for every archive member the extract map places."""
    out = []
    for e in entries:
        for rule in artifact["extract"]:
            d = destination(rule, e.path)
            if d:
                out.append((d, e))
                break
    return out


def generated_members(pp):
    out = {}
    for g in pp.get("generated", []):
        data = generated_text(g).encode("utf-8")
        out[g["path"]] = {"path": g["path"], "type": "file", "size": len(data), "sha256": sha256_hex(data)}
    return out


def bump(src, pack_id, cache_dir, allow_tofu, codesign=None):
    pack = next((p for p in src["packs"] if p["id"] == pack_id), None)
    if pack is None:
        die(f"no pack {pack_id}")
    if pack.get("upstream", {}).get("type") == "none" and not allow_tofu:
        die(f"{pack_id} has no upstream value; rerun with --allow-tofu after a second network agreed (§5.2)")
    ucache = {}
    for p in PLATFORMS:
        pp = pack["platforms"].get(p)
        if not pp or pp["provider"] != "private":
            continue
        members = {}
        total_uncompressed = 0
        downloaded = 0
        for a in pp["artifacts"]:
            path = Path(cache_dir) / a["name"]
            if not path.exists():
                print(f"  fetching {a['urls'][0]}")
                fetch(a["urls"][0], path)
            blob = path.read_bytes()
            digest = sha256_hex(blob)
            expected, how = upstream_value(pack, a, ucache)
            ok, how = upstream_decision(pack.get("upstream", {}).get("type"), expected, digest, how, allow_tofu,
                                        md5=md5_b64(blob))
            if not ok:
                die(f"{a['name']}: {how}")
            print(f"  {a['name']}: {digest} ({len(blob)} B) — {how}")
            a["sha256"], a["size"] = digest, len(blob)
            a["upstreamCheck"] = how
            entries = list_archive(a["kind"], blob)
            sig = pack.get("signature")
            if sig and p in sig["platforms"]:
                if sys.platform != "darwin" and codesign is None:
                    die(f"{pack_id}/{p}: Developer ID signatures are verified with codesign: run --bump {pack_id} on a Mac")
                a["signatureCheck"] = check_signatures(a, entries, sig["teamId"], codesign)
                print(f"    {a['signatureCheck']}")
            if pack.get("buildConfiguration"):
                a["buildConfigurationCheck"] = check_build_configuration(a, entries, pack["buildConfiguration"])
                print(f"    {a['buildConfigurationCheck']}")
            total_uncompressed += sum(e.size for e in entries)
            downloaded += len(blob)
            for k, v in members_of(a, entries).items():
                if k in members and members[k] != v:
                    die(f"{k} differs between two artifacts")
                members[k] = v
        for k, v in generated_members(pp).items():
            if k in members:
                die(f"{k}: an archive already places the file Briglia writes itself")
            members[k] = v
        pp["members"] = [members[k] for k in sorted(members)]
        pp["installedBytes"] = sum(m.get("size", 0) for m in pp["members"])
        pp["peakBytes"] = downloaded + total_uncompressed + (1 << 20)
        print(f"  {p}: {len(pp['members'])} members, installed {pp['installedBytes']} B, peak {pp['peakBytes']} B")


# MARK: bump of the python pack (plan §4.2, M2)

def supported_tags(platform):
    """{(python tag, abi tag, platform tag): rank} as pip on `platform`
    with CPython 3.14 ranks them (packaging.tags order: cpython tags, then
    the compatible tags), stopping at the PY_TRIPLES ceiling. Lower is better."""
    if platform == "macos-arm64":
        plats = []
        for major in range(14, 10, -1):
            plats += [f"macosx_{major}_0_arm64", f"macosx_{major}_0_universal2"]
        plats += [f"macosx_10_{minor}_universal2" for minor in range(16, 3, -1)]
    else:
        arch = "aarch64" if platform == "linux-arm64" else "x86_64"
        plats = []
        for g in range(28, 16 if arch == "aarch64" else 4, -1):
            plats.append(f"manylinux_2_{g}_{arch}")
            legacy = {17: "manylinux2014", 12: "manylinux2010", 5: "manylinux1"}.get(g)
            if legacy and (arch == "x86_64" or g == 17):
                plats.append(f"{legacy}_{arch}")
    cp = f"cp3{PY_MINOR}"
    tags = []
    for abi in (cp, "abi3", "none"):
        tags += [(cp, abi, pl) for pl in plats]
    for minor in range(PY_MINOR - 1, 1, -1):
        tags += [(f"cp3{minor}", "abi3", pl) for pl in plats]
    pys = [f"py3{PY_MINOR}", "py3"] + [f"py3{m}" for m in range(PY_MINOR - 1, -1, -1)]
    for py in pys:
        tags += [(py, "none", pl) for pl in plats]
    tags.append((cp, "none", "any"))
    tags += [(py, "none", "any") for py in pys]
    out = {}
    for i, t in enumerate(tags):
        out.setdefault(t, i)
    return out


def wheel_rank(platform, filename, _cache={}):
    """pip's preference for this wheel on `platform` (lower is better), or
    None when pip there would not install it (free-threaded, too new, other OS)."""
    if not wheel_name_ok(filename):
        return None
    if platform not in _cache:
        _cache[platform] = supported_tags(platform)
    table = _cache[platform]
    pyt, abit, platt = filename[:-4].split("-")[-3:]
    ranks = [table[(a, b, c)] for a in pyt.split(".") for b in abit.split(".") for c in platt.split(".") if (a, b, c) in table]
    return min(ranks) if ranks else None


def build_key(filename):
    """pip's build-tag ordering: no build tag sorts lowest; otherwise
    (leading number, rest) compared, higher preferred."""
    import re
    parts = filename[:-4].split("-")
    if len(parts) != 6:
        return ()
    m = re.match(r"^(\d+)(.*)$", parts[2])
    return (int(m.group(1)), m.group(2)) if m else ()


def uploaded_before(f, cutoff):
    """The file's PyPI upload time is strictly before the cutoff (both ISO 8601, UTC)."""
    from datetime import datetime
    t = f.get("upload_time_iso_8601")
    if not t:
        return False
    parse = lambda x: datetime.fromisoformat(x.replace("Z", "+00:00"))
    return parse(t) < parse(cutoff)


def choose_wheel(platform, files, cutoff):
    """The wheel pip on `platform` would install among files uploaded before
    the cutoff: best tag rank, then the highest build tag, then the name."""
    cands = []
    for f in files:
        if f.get("packagetype") != "bdist_wheel" or f.get("yanked") or not uploaded_before(f, cutoff):
            continue
        r = wheel_rank(platform, f["filename"])
        if r is not None:
            cands.append((r, f))
    if not cands:
        return None
    best = min(r for r, _ in cands)
    top = [f for r, f in cands if r == best]
    return sorted(top, key=lambda f: (build_key(f["filename"]), f["filename"]), reverse=True)[0]


def bump_python(pack, cache_dir, run=None, pypi=None):
    """Resolves the lock per platform with uv, picks each platform's wheel
    exactly as pip there would, downloads it and checks it against PyPI's
    published SHA-256, then records the interpreter archive, the wheels (as
    artifacts), the lock file and its hash, and the estimated sizes."""
    import re
    import subprocess
    run = run or (lambda cmd, env: subprocess.run(cmd, env=env, capture_output=True, text=True, check=True).stdout)
    pypi = pypi or (lambda n, v: json.load(urllib.request.urlopen(urllib.request.Request(
        f"https://pypi.org/pypi/{n}/{v}/json", headers={"User-Agent": "briglia-toolchain-pins"}), timeout=60)))
    cfg = pack["python"]
    req = ROOT / cfg["requirements"]
    req_sha = sha256_hex(req.read_bytes())
    uv_version = run(["uv", "--version"], dict(os.environ)).strip()
    ucache = {}
    for p in PLATFORMS:
        pp = pack["platforms"].get(p)
        if not pp or pp["provider"] != "private":
            continue
        tri = PY_TRIPLES[p]
        interp = [a for a in pp["artifacts"] if a["kind"] != "wheel"]
        if len(interp) != 1 or interp[0]["kind"] != "tar.gz":
            die(f"python/{p}: exactly one interpreter tar.gz artifact is expected")
        a = interp[0]
        path = Path(cache_dir) / a["name"]
        if not path.exists():
            print(f"  fetching {a['urls'][0]}")
            fetch(a["urls"][0], path)
        blob = path.read_bytes()
        digest = sha256_hex(blob)
        expected, how = upstream_value(pack, a, ucache)
        ok, how = upstream_decision(pack.get("upstream", {}).get("type"), expected, digest, how, False)
        if not ok:
            die(f"{a['name']}: {how}")
        a["sha256"], a["size"], a["upstreamCheck"] = digest, len(blob), how
        placed = members_of(a, list_archive("tar.gz", blob))
        interp_bytes = sum(m.get("size", 0) for m in placed.values())
        stdlib_py = sum(m.get("size", 0) for k, m in placed.items()
                        if k.startswith(f"python/lib/python3.{PY_MINOR}/") and k.endswith(".py"))
        print(f"  {a['name']}: {digest} ({len(blob)} B) — {how}")
        cmd = ["uv", "pip", "compile", str(req), "--python-version", f"3.{PY_MINOR}", "--python-platform", tri["uv"],
               "--only-binary", ":all:", "--no-header", "--no-annotate", "--exclude-newer", cfg["excludeNewer"], "--refresh", "-q"]
        env = dict(os.environ)
        if tri.get("macos"):
            env["MACOSX_DEPLOYMENT_TARGET"] = tri["macos"]
        resolved = []
        for line in run(cmd, env).splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            m = re.match(r"^([A-Za-z0-9][A-Za-z0-9._-]*)==([^\s;]+)$", line)
            if not m:
                die(f"python/{p}: unexpected uv output line {line!r}")
            resolved.append((norm_name(m.group(1)), m.group(2)))
        wheels, rows = [], []
        wheel_unc = wheel_py = 0
        for n, v in sorted(resolved):
            meta = pypi(n, v)
            f = choose_wheel(p, meta.get("urls", []), cfg["excludeNewer"])
            if f is None:
                die(f"python/{p}: {n}=={v} has no wheel uploaded before {cfg['excludeNewer']} that pip on {p} would install")
            wpath = Path(cache_dir) / f["filename"]
            if not wpath.exists():
                fetch(f["url"], wpath)
            wblob = wpath.read_bytes()
            wd = sha256_hex(wblob)
            if wd != f["digests"]["sha256"] or len(wblob) != f["size"]:
                die(f"{f['filename']}: SHA-256 or size differs from PyPI's published values")
            if wheel_identity(f["filename"]) != (n, v) and wheel_identity(f["filename"])[0] != n:
                die(f"{f['filename']} does not carry {n}=={v}")
            with zipfile.ZipFile(io.BytesIO(wblob)) as z:
                for i in z.infolist():
                    wheel_unc += i.file_size
                    if i.filename.endswith(".py"):
                        wheel_py += i.file_size
            wheels.append({"name": f["filename"], "urls": [f["url"]], "kind": "wheel", "extract": [],
                           "sha256": wd, "size": len(wblob), "upstreamCheck": "PyPI published SHA-256 and size"})
            rows.append(f"{wheel_identity(f['filename'])[0]}=={wheel_identity(f['filename'])[1]} --hash=sha256:{wd}")
            print(f"  {p}: {f['filename']}")
        header = [LOCK_MAGIC,
                  f"# platform: {p} ({tri['uv']}{', macOS ' + tri['macos'] if tri.get('macos') else ''}), CPython 3.{PY_MINOR}",
                  f"# input: {cfg['requirements']} sha256 {req_sha}",
                  f"# resolved by: {uv_version} pip compile --python-version 3.{PY_MINOR} --python-platform {tri['uv']} "
                  f"--only-binary :all: --exclude-newer {cfg['excludeNewer']}",
                  "# one wheel per package: the one pip on this platform prefers, fetched by Briglia and installed offline"]
        text = "\n".join(header + rows) + "\n"
        lock_path = f"packs/python/{p}.lock"
        (ROOT / lock_path).write_text(text, encoding="utf-8")
        pp["lockFile"], pp["lockSha256"] = lock_path, sha256_hex(text.encode("utf-8"))
        pp["artifacts"] = [a] + wheels
        pp["members"] = []
        # Members are recorded at install (§4.2); sizes are estimated from
        # the archives: the interpreter, the unpacked wheels, their byte code
        # (≈ 1.4 × their .py) and the compiled standard library (≈ 0.7 × its
        # .py), measured on macOS arm64 2026-12-05 (M2 calibration).
        pp["installedBytes"] = interp_bytes + wheel_unc + int(1.4 * wheel_py) + int(0.7 * stdlib_py) + (1 << 20)
        pp["peakBytes"] = pp["installedBytes"] + sum(x["size"] for x in pp["artifacts"]) + (32 << 20)
        print(f"  {p}: {len(wheels)} wheels, lock {pp['lockSha256'][:16]}…, installed ≈ {pp['installedBytes']} B, peak ≈ {pp['peakBytes']} B")


# MARK: self-test (offline)

def self_test():
    fails = 0

    def check(name, ok):
        nonlocal fails
        print(("✔ " if ok else "✖ ") + name)
        fails += 0 if ok else 1

    # Canonical JSON spelling shared with PackCanonicalJSON (its selftest pins this vector).
    check("canonical JSON sorts keys and keeps non-ASCII", canonical({"b": 1, "a": "é\n"}) == '{"a":"é\\n","b":1}')
    pack = {"id": "t", "version": "1.0", "platforms": {"macos-arm64": {"provider": "private", "recipe": 1,
            "artifacts": [{"sha256": "a" * 64, "kind": "tar.gz", "extract": [{"from": "x/", "to": ""}]}]}}}
    check("pin digest is stable", pin_digest(pack, "macos-arm64") == pin_digest(json.loads(json.dumps(pack)), "macos-arm64"))
    rule_dir, rule_file = {"from": "top/", "to": ""}, {"from": "top/bin/rg", "to": "rg"}
    check("folder rule maps contents", destination(rule_dir, "top/bin/rg") == "bin/rg" and destination(rule_dir, "top") == "")
    check("file rule maps one member", destination(rule_file, "top/bin/rg") == "rg" and destination(rule_file, "top/x") is None)
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as t:
        for name, data in (("top/rg", b"bin"), ("top/LICENSE", b"lic"), ("top/doc/x", b"doc")):
            ti = tarfile.TarInfo(name)
            ti.size = len(data)
            t.addfile(ti, io.BytesIO(data))
    art = {"extract": [{"from": "top/rg", "to": "rg"}, {"from": "top/LICENSE", "to": "LICENSE"}]}
    m = members_of(art, list_archive("tar.gz", buf.getvalue()))
    check("selected members only", sorted(m) == ["LICENSE", "rg"] and m["rg"]["sha256"] == sha256_hex(b"bin"))
    art2 = {"extract": [{"from": "top/", "to": "pkg"}]}
    m2 = members_of(art2, list_archive("tar.gz", buf.getvalue()))
    check("implied folders are members", "pkg" in m2 and "pkg/doc" in m2 and m2["pkg/doc"]["type"] == "dir")
    bad = {"format": 1, "packs": [{"id": "tmp", "version": "1", "names": {"en": "", "it": ""}, "layer": "setup", "scope": "load",
                                    "exposure": "briglia-output", "platforms": {}}]}
    check("reserved ids refused", any("invalid pack id" in p for p in validate(bad, False)))
    bad2 = json.loads(json.dumps(bad))
    bad2["packs"][0]["id"] = "ok"
    bad2["packs"][0]["platforms"] = {"macos-arm64": {"provider": "private", "commands": [{"name": "../x", "member": "a"}],
                                                     "artifacts": [{"name": "a", "urls": ["http://x"], "kind": "tar.gz", "extract": [{"from": "a", "to": "a"}]}]}}
    probs = validate(bad2, False)
    check("plain-http addresses refused", any("https" in p for p in probs))
    check("hostile command names refused", any("command name" in p for p in probs))
    check("a declared upstream value that is missing is refused even with --allow-tofu",
          upstream_decision("github-digest", None, "a" * 64, "GitHub asset digest", True)[0] is False)
    check("a mismatching upstream value is refused", upstream_decision("sha256-file", "b" * 64, "a" * 64, "x", True)[0] is False)
    ok, how = upstream_decision("none", None, "a" * 64, "none", True)
    check("trust on first fetch only for upstream none, and disclosed", ok and "TRUST ON FIRST FETCH" in how
          and upstream_decision("none", None, "a" * 64, "none", False)[0] is False)
    # gcs-md5 (Chrome for Testing, §31.2): the MD5 header must match, and the
    # SHA-256 pin still needs --allow-tofu (a second network).
    m = md5_b64(b"briglia")
    ok, how = upstream_decision("gcs-md5", m, "a" * 64, "GCS", True, md5=m)
    check("gcs-md5: a matching MD5 is accepted only with --allow-tofu, and disclosed",
          ok and "TRUSTED ON FIRST FETCH" in how and upstream_decision("gcs-md5", m, "a" * 64, "GCS", False, md5=m)[0] is False)
    check("gcs-md5: a different or missing MD5 is refused",
          upstream_decision("gcs-md5", m, "a" * 64, "GCS", True, md5=md5_b64(b"other"))[0] is False
          and upstream_decision("gcs-md5", None, "a" * 64, "GCS", True, md5=m)[0] is False)
    # The python pack (M2): pip's wheel choice per platform, the lock.
    wr = wheel_rank
    check("wheel choice: cp314 macOS arm64 and universal2 wheels fit macOS 14; newer macOS, free-threaded and other CPUs do not",
          wr("macos-arm64", "a-1-cp314-cp314-macosx_11_0_arm64.whl") is not None
          and wr("macos-arm64", "a-1-cp314-cp314-macosx_10_15_universal2.whl") is not None
          and wr("macos-arm64", "a-1-cp314-cp314-macosx_15_0_arm64.whl") is None
          and wr("macos-arm64", "a-1-cp314-cp314t-macosx_11_0_arm64.whl") is None
          and wr("macos-arm64", "a-1-cp314-cp314-macosx_11_0_x86_64.whl") is None)
    check("wheel choice: manylinux up to glibc 2.28 on the right CPU; musl and newer glibc refused",
          wr("linux-arm64", "a-1-cp314-cp314-manylinux_2_28_aarch64.whl") is not None
          and wr("linux-arm64", "a-1-cp314-cp314-manylinux2014_aarch64.manylinux_2_17_aarch64.whl") is not None
          and wr("linux-arm64", "a-1-cp314-cp314-manylinux_2_31_aarch64.whl") is None
          and wr("linux-arm64", "a-1-cp314-cp314-musllinux_1_2_aarch64.whl") is None
          and wr("linux-x64", "a-1-cp314-cp314-manylinux_2_28_aarch64.whl") is None
          and wr("linux-x64", "a-1-cp39-abi3-manylinux1_x86_64.whl") is not None)
    check("wheel choice: pip's order (the CPU-specific cp314 build before abi3, before pure Python)",
          wr("linux-x64", "a-1-cp314-cp314-manylinux_2_17_x86_64.whl") < wr("linux-x64", "a-1-cp312-abi3-manylinux_2_28_x86_64.whl")
          < wr("linux-x64", "a-1-py3-none-any.whl"))
    lock = LOCK_MAGIC + "\n# x\nfoo_bar==1.0 --hash=sha256:" + "a" * 64 + "\n"
    check("lock: rows parse with normalised names", parse_lock(lock) == [("foo-bar", "1.0", "a" * 64)])
    for bad_lock in ("# other\n", lock + "foo-bar==2 --hash=sha256:" + "b" * 64 + "\n", lock.replace("a" * 64, "z" * 64)):
        try:
            parse_lock(bad_lock)
            ok = False
        except ValueError:
            ok = True
        check("lock: a missing magic line, a duplicate name or a malformed hash is refused", ok)
    old_ok = {"packagetype": "bdist_wheel", "upload_time_iso_8601": "2026-11-30T10:00:00.000000Z"}
    files = [dict(old_ok, filename="foo-1.0-py3-none-any.whl"),
             dict(old_ok, filename="foo-1.0-cp314-cp314-manylinux_2_28_x86_64.whl", upload_time_iso_8601="2026-12-02T00:00:00Z")]
    check("wheel choice: files uploaded after the cutoff are never chosen, even when better ranked",
          choose_wheel("linux-x64", files, "2026-12-01T00:00:00Z")["filename"] == "foo-1.0-py3-none-any.whl"
          and choose_wheel("linux-x64", files, "2026-12-03T00:00:00Z")["filename"].endswith("x86_64.whl"))
    builds = [dict(old_ok, filename="foo-1.0-1-py3-none-any.whl"), dict(old_ok, filename="foo-1.0-2-py3-none-any.whl"),
              dict(old_ok, filename="foo-1.0-py3-none-any.whl")]
    check("wheel choice: equal tags prefer the highest build tag, as pip does",
          choose_wheel("linux-x64", builds, "2026-12-01T00:00:00Z")["filename"] == "foo-1.0-2-py3-none-any.whl")
    check("wheel names: plain only", wheel_name_ok("a-1-py3-none-any.whl") and not wheel_name_ok("../a-1-py3-none-any.whl")
          and not wheel_name_ok("a-1-any.whl"))
    # M3: ffmpeg's build configuration, Developer ID checks at pin time, generated files.
    def refuses(fn):
        import contextlib
        try:
            with contextlib.redirect_stderr(io.StringIO()):
                fn()
            return False
        except SystemExit:
            return True
    gpl = b"\x00--prefix=/x --enable-gpl --enable-version3 --enable-libx264 --disable-doc\x00"
    check("build configuration: the configure line is read from the bytes", build_configuration(b"junk" + gpl) ==
          "--prefix=/x --enable-gpl --enable-version3 --enable-libx264 --disable-doc"
          and build_configuration(b"--deltaq-mode=1 requires --enable-tpl-model=1\x00") is None)
    try:
        build_configuration(gpl + b"--prefix=/y --enable-gpl --enable-a --enable-b\x00")
        two = False
    except ValueError:
        two = True
    check("build configuration: two different configure lines are ambiguous", two)
    rule = {"require": ["--enable-gpl", "--enable-version3"], "forbid": ["--enable-nonfree"]}
    macho = b"\xcf\xfa\xed\xfe" + b"\x00" * 60
    art = {"name": "ffmpeg.zip", "extract": [{"from": "ffmpeg", "to": "ffmpeg"}]}
    ok_line = check_build_configuration(art, [Entry("ffmpeg", "file", 1, macho + gpl)], rule)
    check("build configuration: a GPL build without nonfree is recorded", "--enable-nonfree absent" in ok_line)
    nonfree = macho + b"\x00--prefix=/x --enable-gpl --enable-version3 --enable-nonfree --enable-libfdk-aac\x00"
    check("build configuration: --enable-nonfree refuses the pin",
          refuses(lambda: check_build_configuration(art, [Entry("ffmpeg", "file", 1, nonfree)], rule)))
    check("build configuration: a missing --enable-gpl refuses the pin",
          refuses(lambda: check_build_configuration(art, [Entry("ffmpeg", "file", 1, macho + b"\x00--prefix=/x --enable-version3 --enable-a --enable-b\x00")], rule)))
    check("build configuration: a binary without a configure line refuses the pin",
          refuses(lambda: check_build_configuration(art, [Entry("ffmpeg", "file", 1, macho)], rule)))
    check("build configuration: an artifact without an executable member refuses the pin",
          refuses(lambda: check_build_configuration(art, [Entry("ffmpeg", "file", 1, b"text" + gpl)], rule)))
    calls = []

    def fake(team_ok, wrong_ok):
        def run(path, team):
            calls.append(team)
            return (0 if (team_ok if team != "AAAAAAAAAA" else wrong_ok) else 3), "fake"
        return run
    rec = check_signatures(art, [Entry("ffmpeg", "file", 1, macho)], "KU3N25YGLU", fake(True, False))
    check("Developer ID: the right team passes and a wrong team is refused, and both are asked",
          "KU3N25YGLU" in rec and calls == ["KU3N25YGLU", "AAAAAAAAAA"])
    check("Developer ID: a failed requirement refuses the pin",
          refuses(lambda: check_signatures(art, [Entry("ffmpeg", "file", 1, macho)], "KU3N25YGLU", fake(False, False))))
    check("Developer ID: a codesign that also accepts a wrong team refuses the pin (the check would prove nothing)",
          refuses(lambda: check_signatures(art, [Entry("ffmpeg", "file", 1, macho)], "KU3N25YGLU", fake(True, True))))
    gpack = {"id": "g", "version": "1", "platforms": {"macos-arm64": {"provider": "private", "recipe": 1,
             "artifacts": [{"sha256": "a" * 64, "kind": "zip", "extract": [{"from": "x", "to": "x"}]}],
             "generated": [{"path": "fonts.conf", "file": "packs/fonts/fonts-macos.conf"}]}}}
    d1 = pin_digest(gpack, "macos-arm64")
    gpack2 = json.loads(json.dumps(gpack))
    gpack2["platforms"]["macos-arm64"]["generated"][0]["file"] = "packs/fonts/fonts-linux.conf"
    gpack3 = json.loads(json.dumps(gpack))
    del gpack3["platforms"]["macos-arm64"]["generated"]
    check("generated files: their text is part of the pin identity", d1 != pin_digest(gpack2, "macos-arm64") != pin_digest(gpack3, "macos-arm64"))
    src = json.loads(SOURCE.read_text())
    check("packs.json validates and is fully recorded", validate(src, True) == [])
    edited = json.loads(json.dumps(src))
    fp = next(x for x in edited["packs"] if x["id"] == "fonts")["platforms"]["macos-arm64"]
    next(m for m in fp["members"] if m["path"] == "fonts.conf")["sha256"] = "0" * 64
    check("generated files: a fonts.conf that differs from its recorded member fails validation",
          any("generated file fonts.conf" in p for p in validate(edited, True)))
    unsigned = json.loads(json.dumps(src))
    for a in next(x for x in unsigned["packs"] if x["id"] == "ffmpeg")["platforms"]["macos-arm64"]["artifacts"]:
        a.pop("signatureCheck", None)
    check("Developer ID: an ffmpeg pin without its recorded check fails validation",
          any("Developer ID check" in p for p in validate(unsigned, True)))
    unbuilt = json.loads(json.dumps(src))
    next(x for x in unbuilt["packs"] if x["id"] == "ffmpeg")["platforms"]["macos-arm64"]["artifacts"][0].pop("buildConfigurationCheck", None)
    check("build configuration: an ffmpeg pin without its recorded check fails validation",
          any("build configuration was not checked" in p for p in validate(unbuilt, True)))
    tampered = json.loads(json.dumps(src))
    for pack in tampered["packs"]:
        for pp in pack["platforms"].values():
            if pp.get("lockSha256"):
                pp["lockSha256"] = "0" * 64
    check("a lock file that differs from its recorded lockSha256 fails validation",
          any("lockSha256" in p for p in validate(tampered, True)))
    swapped = json.loads(json.dumps(src))
    for pack in swapped["packs"]:
        for pp in pack["platforms"].values():
            for a in pp.get("artifacts", []):
                if a["kind"] == "wheel":
                    a["sha256"] = "1" * 64
                    break
    check("a wheel whose hash is not the lock's fails validation", any("disagree" in p for p in validate(swapped, True)))
    for pid, idx in (("ripgrep", 0), ("python", 0)):
        unrec = json.loads(json.dumps(src))
        pk = next(x for x in unrec["packs"] if x["id"] == pid)
        for k in ("sha256", "size", "upstreamCheck"):
            pk["platforms"]["macos-arm64"]["artifacts"][idx].pop(k, None)
        check(f"an unrecorded {pid} artifact (first of its platform) fails validation",
              any("is not recorded" in p for p in validate(unrec, True)))
    print(f"\n{'all' if fails == 0 else fails} self-test check(s) {'passed' if fails == 0 else 'FAILED'}")
    return 1 if fails else 0


def main():
    ap = argparse.ArgumentParser()
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--generate", action="store_true")
    g.add_argument("--check", action="store_true")
    g.add_argument("--bump")
    g.add_argument("--self-test", action="store_true")
    ap.add_argument("--cache")
    ap.add_argument("--allow-tofu", action="store_true")
    a = ap.parse_args()
    if a.self_test:
        return self_test()
    src = json.loads(SOURCE.read_text())
    if a.bump:
        problems = validate(src, False)
        if problems:
            die("; ".join(problems))
        cache = a.cache or tempfile.mkdtemp(prefix="toolchain-pins-")
        pack = next((p for p in src["packs"] if p["id"] == a.bump), None)
        if pack is not None and "python" in pack:
            bump_python(pack, cache)
        else:
            bump(src, a.bump, cache, a.allow_tofu)
        SOURCE.write_text(json.dumps(src, indent=2, ensure_ascii=False) + "\n")
        print(f"✔ recorded {a.bump}; now run --generate")
        return 0
    problems = validate(src, True)
    if problems:
        die("; ".join(problems))
    text = render(src)
    if a.generate:
        OUT.write_text(text)
        print(f"✔ wrote {OUT.relative_to(ROOT)} ({len(src['packs'])} packs)")
        return 0
    current = OUT.read_text() if OUT.exists() else ""
    if current != text:
        die(f"{OUT.relative_to(ROOT)} differs from packs/packs.json: run scripts/toolchain_pins.py --generate")
    print(f"✔ compiled pins match packs/packs.json ({len(src['packs'])} packs)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
