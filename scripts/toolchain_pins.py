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
KINDS = {"tar.gz", "zip", "dmg", "deb-tarball"}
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
    return sha256_hex(canonical(obj).encode("utf-8"))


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
                o["commands"] = [{"name": c["name"], "member": c["member"], "env": dict(c.get("env", {}))} for c in pp["commands"]]
            plats[p] = o
        entries.append({"id": pack["id"], "version": pack["version"], "dependsOn": list(pack.get("dependsOn", [])), "platforms": plats})
    return sha256_hex(canonical({"format": 1, "pins": entries}).encode("utf-8"))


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
        if "signature" in pack:
            problems.append(f"{pid}: Developer ID verification at pin time is not implemented yet (it arrives with the first signed pack)")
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
                for k in c.get("env", {}):
                    if not k.replace("_", "").isalnum() or not k.isupper():
                        problems.append(f"{pid}/{p}: environment name {k!r}")
            if prov != "private":
                if pp.get("artifacts") or pp.get("commands"):
                    problems.append(f"{pid}/{p}: only private providers carry artifacts or commands")
                continue
            arts = pp.get("artifacts", [])
            if not arts:
                problems.append(f"{pid}/{p}: a private pin needs artifacts")
            for a in arts:
                if a.get("kind") not in KINDS:
                    problems.append(f"{pid}/{p}: artifact kind {a.get('kind')!r}")
                if not a.get("urls") or any(not u.startswith("https://") for u in a["urls"]):
                    problems.append(f"{pid}/{p}: artifact addresses must be https")
                if not a.get("extract"):
                    problems.append(f"{pid}/{p}: artifact {a.get('name')} has no extract map")
                if need_recorded and (len(a.get("sha256", "")) != 64 or not a.get("size") or not a.get("upstreamCheck")):
                    problems.append(f"{pid}/{p}: artifact {a.get('name')} is not recorded (run --bump {pid})")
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
            "commands": [{"name": c["name"], "member": c["member"], "env": c.get("env", {})} for c in pp.get("commands", [])],
        }
        if pp.get("lockSha256"):
            o["lockSha256"] = pp["lockSha256"]
        out["platforms"][p] = o
    return out


def render(src):
    packs = src["packs"]
    pins = [swift_pin(p) for p in packs]
    body = canonical(pins)
    digests = {p["id"]: {pl: pin_digest(p, pl) for pl in PLATFORMS if p["platforms"].get(pl, {}).get("provider") == "private"} for p in packs}
    for text in (body, canonical(digests)):
        if '"#' in text:
            die("the pin JSON contains the sequence \"#, which the raw string literal cannot hold")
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
        f"    static let pinDigestsJSON = #\"{canonical(digests)}\"#\n"
        f"    static let pinsJSON = #\"{body}\"#\n"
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
    die(f"{pack['id']}: unknown upstream type {kind!r}")


def upstream_decision(kind, expected, digest, how, allow_tofu):
    """(accepted, what was checked). A declared independent value must be
    found and match; trust on first fetch only for `upstream: none` with
    --allow-tofu, and then it says so (never as a verified upstream value)."""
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


def bump(src, pack_id, cache_dir, allow_tofu):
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
            ok, how = upstream_decision(pack.get("upstream", {}).get("type"), expected, digest, how, allow_tofu)
            if not ok:
                die(f"{a['name']}: {how}")
            print(f"  {a['name']}: {digest} ({len(blob)} B) — {how}")
            a["sha256"], a["size"] = digest, len(blob)
            a["upstreamCheck"] = how
            entries = list_archive(a["kind"], blob)
            total_uncompressed += sum(e.size for e in entries)
            downloaded += len(blob)
            for k, v in members_of(a, entries).items():
                if k in members and members[k] != v:
                    die(f"{k} differs between two artifacts")
                members[k] = v
        pp["members"] = [members[k] for k in sorted(members)]
        pp["installedBytes"] = sum(m.get("size", 0) for m in pp["members"])
        pp["peakBytes"] = downloaded + total_uncompressed + (1 << 20)
        print(f"  {p}: {len(pp['members'])} members, installed {pp['installedBytes']} B, peak {pp['peakBytes']} B")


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
    src = json.loads(SOURCE.read_text())
    check("packs.json validates and is fully recorded", validate(src, True) == [])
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
