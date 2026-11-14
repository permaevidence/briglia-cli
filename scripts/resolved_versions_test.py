#!/usr/bin/env python3
"""Release builds must use exactly the Swift package versions in Package.resolved.

Static checks (always, no network):
  * every `swift build` in .github/workflows/release-signed.yml passes
    --force-resolved-versions (SwiftPM then fails instead of silently
    resolving a different version when Package.resolved is stale);
  * Package.resolved is version 3, has an originHash, and pins every
    Package.swift dependency (same URL) at an exact version + revision that
    satisfies the manifest's `from:` requirement (same major, not below);
  * no pin without a manifest dependency except known transitive ones that
    a pinned package declares (swift-asn1 via swift-crypto);
    (SwiftPM's staleness test is the originHash over the dependency URLs: a
    raised `from:` alone is NOT detected by the flag, which is why this
    static requirement check exists);
  * deliberate breaks on in-memory copies (a build without the flag, a
    missing pin, a pin below `from:`, a branch pin) must fail.

Live check (--live; needs network to github.com, uses the SwiftPM cache):
in a scratch copy of the manifest, `swift package resolve
--force-resolved-versions` must succeed on the committed Package.resolved and
FAIL on a stale one (a removed pin, an added dependency), while the
same stale copies WITHOUT the flag resolve silently (positive control: the
flag is what makes the difference).

Checkout check (--checkouts <dir>, e.g. .build/checkouts): every pinned
package, at its pinned revision, offers a manifest the release toolchain
(Swift 6.1) accepts. Package.resolved must be produced by that toolchain: a
newer Swift picks newer transitive versions that 6.1 rejects.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKFLOW = os.path.join(ROOT, ".github", "workflows", "release-signed.yml")
FLAG = "--force-resolved-versions"
# transitive pins a pinned package declares itself (checked against the resolved file only)
TRANSITIVE = {"swift-asn1": "swift-crypto",
              # phone channel: swift-nio's own dependencies (swift-nio-ssl needs no others)
              "swift-atomics": "swift-nio", "swift-collections": "swift-nio", "swift-system": "swift-nio"}
# The release image's Swift. Package.resolved must come from this toolchain:
# a newer Swift resolves newer transitive packages whose manifests it rejects
# (swift-collections 1.7.x declares tools 6.4), and release builds force the file.
RELEASE_TOOLS = (6, 1)
# …and its full version: SwiftPM compares patch levels too, both when it picks
# a version-specific manifest by file name and when it reads the tools version.
RELEASE_TOOLCHAIN = (6, 1, 3)


def norm(url):
    return re.sub(r"\.git$", "", url.strip().rstrip("/")).lower()


def semver(v):
    m = re.match(r"^(\d+)\.(\d+)\.(\d+)$", v or "")
    return tuple(int(x) for x in m.groups()) if m else None


def check_workflow(text):
    errs = []
    builds = re.findall(r"^\s*run:\s*(swift build[^\n]*)$", text, re.M)
    other = [l for l in text.splitlines() if "swift build" in l and not re.match(r"^\s*run:\s*swift build", l)
             and not l.strip().startswith("#")]
    if len(builds) != 3:
        errs.append(f"expected 3 release `swift build` steps, found {len(builds)}")
    for b in builds:
        if FLAG not in b.split("#")[0].split():
            errs.append(f"release build without {FLAG}: {b!r}")
    for l in other:
        errs.append(f"swift build outside a plain run step (not checked): {l.strip()!r}")
    return errs


def check_resolved(manifest, resolved_text):
    errs = []
    try:
        res = json.loads(resolved_text)
    except ValueError as e:
        return [f"Package.resolved is not JSON: {e}"]
    if res.get("version") != 3 or not re.match(r"^[0-9a-f]{64}$", res.get("originHash") or ""):
        errs.append("Package.resolved must be version 3 with an originHash")
    found = re.findall(r'\.package\(url:\s*"([^"]+)",\s*(from|exact):\s*"([^"]+)"\)', manifest)
    deps = [(url, req) for url, _, req in found]
    exact = {norm(url) for url, kind, _ in found if kind == "exact"}
    if not deps or re.search(r"\.package\((?!url:\s*\"[^\"]+\",\s*(?:from|exact):)", manifest):
        errs.append("Package.swift dependencies must all be `.package(url:, from:)` or `.package(url:, exact:)` (others are not checked)")
    pins = {norm(p.get("location", "")): p for p in res.get("pins", [])}
    for url, req in deps:
        pin = pins.get(norm(url))
        if not pin:
            errs.append(f"no Package.resolved pin for {url}")
            continue
        st = pin.get("state") or {}
        have, want = semver(st.get("version")), semver(req)
        if not have or not re.match(r"^[0-9a-f]{40}$", st.get("revision") or "") or "branch" in st:
            errs.append(f"{url}: pin must be an exact version + 40-hex revision (got {st})")
            continue
        if norm(url) in exact:
            if have != want:
                errs.append(f"{url}: pinned {st.get('version')} is not the exact: {req} the manifest requires")
        elif not want or have[0] != want[0] or have < want:
            errs.append(f"{url}: pinned {st.get('version')} does not satisfy from: {req}")
    manifest_ids = {norm(u).rsplit("/", 1)[-1] for u, _ in deps}
    for p in res.get("pins", []):
        ident = p.get("identity")
        if ident in manifest_ids:
            continue
        if TRANSITIVE.get(ident) not in manifest_ids:
            errs.append(f"unexpected pin {ident!r} (not a manifest dependency or a known transitive one)")
    return errs


def tools_version(manifest_text):
    m = re.match(r"\s*//\s*swift-tools-version:\s*(\d+)\.(\d+)(?:\.(\d+))?", manifest_text)
    return (int(m.group(1)), int(m.group(2)), int(m.group(3) or 0)) if m else None


def selected_manifest(package_dir, toolchain=None):
    """The manifest SwiftPM's `toolchain` reads in `package_dir`, and the tools
    version it declares: the version-specific Package@swift-X[.Y[.Z]].swift
    with the highest X.Y.Z not above the toolchain, else Package.swift. (The
    FILE NAME selects the manifest; what it declares inside is checked after.)"""
    toolchain = tuple(toolchain or RELEASE_TOOLCHAIN) + (0, 0)
    toolchain = toolchain[:3]
    best = None
    for name in os.listdir(package_dir):
        m = re.match(r"^Package@swift-(\d+)(?:\.(\d+))?(?:\.(\d+))?\.swift$", name)
        if not m:
            continue
        v = tuple(int(x or 0) for x in m.groups())
        if v <= toolchain and (best is None or v > best[0]):
            best = (v, name)
    name = best[1] if best else "Package.swift"
    path = os.path.join(package_dir, name)
    if not os.path.exists(path):
        return name, None
    return name, tools_version(open(path, encoding="utf-8").read())


def manifest_selection_breaks():
    """Deliberate breaks for the selection rule, on scratch directories."""
    def make(files):
        d = tempfile.mkdtemp(prefix="resolved-manifest-")
        for name, tools in files.items():
            with open(os.path.join(d, name), "w", encoding="utf-8") as f:
                f.write(f"// swift-tools-version:{tools}\n")
        return d
    cases = [
        # (files, expected manifest, acceptable for 6.1?)
        ({"Package.swift": "6.4", "Package@swift-6.4.swift": "6.1"}, "Package.swift", False),   # Codex S0 r1 note 4
        ({"Package.swift": "6.4", "Package@swift-6.0.swift": "6.0"}, "Package@swift-6.0.swift", True),
        ({"Package.swift": "5.9", "Package@swift-6.1.swift": "6.1", "Package@swift-6.0.swift": "6.0"}, "Package@swift-6.1.swift", True),
        ({"Package.swift": "6.1"}, "Package.swift", True),
        ({"Package.swift": "6.2"}, "Package.swift", False),
        # patch levels count (Codex S0 r2 note 3): 6.1.99 is above the 6.1.3 toolchain
        ({"Package.swift": "6.4", "Package@swift-6.1.99.swift": "6.1"}, "Package.swift", False),
        ({"Package.swift": "6.4", "Package@swift-6.1.3.swift": "6.1.3"}, "Package@swift-6.1.3.swift", True),
        ({"Package.swift": "6.1.4"}, "Package.swift", False),
    ]
    wrong = []
    for files, want_name, want_ok in cases:
        d = make(files)
        name, tools = selected_manifest(d)
        ok = tools is not None and tools <= RELEASE_TOOLCHAIN
        if name != want_name or ok != want_ok:
            wrong.append(f"{files}: selected {name} (tools {tools}), acceptable={ok}")
        shutil.rmtree(d, ignore_errors=True)
    return wrong


def check_checkout_tools(resolved_text, checkouts):
    """Every pinned package, at its pinned revision, must offer a manifest the
    release toolchain accepts: the manifest SwiftPM selects for that toolchain
    (`selected_manifest`) must declare a tools version at or below it."""
    errs = []
    for pin in json.loads(resolved_text).get("pins", []):
        ident, want = pin.get("identity"), (pin.get("state") or {}).get("revision")
        d = os.path.join(checkouts, norm(pin.get("location", "")).rsplit("/", 1)[-1])
        if not os.path.isdir(d):
            errs.append(f"{ident}: no checkout in {checkouts}")
            continue
        have = subprocess.run(["git", "-C", d, "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
        if have != want:
            errs.append(f"{ident}: checkout is at {have[:10]}, Package.resolved pins {str(want)[:10]}")
            continue
        name, tools = selected_manifest(d)
        if tools is None or tools > RELEASE_TOOLCHAIN:
            errs.append(f"{ident} {pin['state'].get('version')}: Swift {RELEASE_TOOLS[0]}.{RELEASE_TOOLS[1]} would read {name}, "
                        f"which declares tools version {tools} (Package.resolved was probably produced by a newer toolchain)")
    return errs


def static_checks():
    wf = open(WORKFLOW, encoding="utf-8").read()
    manifest = open(os.path.join(ROOT, "Package.swift"), encoding="utf-8").read()
    resolved = open(os.path.join(ROOT, "Package.resolved"), encoding="utf-8").read()
    results = [("manifest selection follows the file name, then checks the declared tools version", manifest_selection_breaks()),
               ("release-signed.yml: every release build forces Package.resolved", check_workflow(wf)),
               ("Package.resolved pins every manifest dependency exactly", check_resolved(manifest, resolved))]
    res = json.loads(resolved)

    def drop(ident):
        r = json.loads(resolved)
        r["pins"] = [p for p in r["pins"] if p["identity"] != ident]
        return json.dumps(r)

    def set_state(ident, **state):
        r = json.loads(resolved)
        for p in r["pins"]:
            if p["identity"] == ident:
                p["state"] = state
        return json.dumps(r)

    breaks = [
        ("macOS release build without the flag", lambda: check_workflow(wf.replace("swift build -c release " + FLAG, "swift build -c release", 1))),
        ("Linux release build without the flag", lambda: check_workflow(wf.replace("--static-swift-stdlib " + FLAG, "--static-swift-stdlib", 1))),
        ("flag only in a comment", lambda: check_workflow(wf.replace("swift build -c release " + FLAG, "swift build -c release # " + FLAG, 1))),
        ("a fourth build step without the flag", lambda: check_workflow(wf + "\n      - name: extra\n        run: swift build -c release\n")),
        ("missing pin", lambda: check_resolved(manifest, drop("swift-argument-parser"))),
        ("pin below from:", lambda: check_resolved(manifest.replace('from: "1.5.0"', 'from: "1.9.0"'), resolved)),
        ("next-major pin", lambda: check_resolved(manifest.replace('from: "3.0.0"', 'from: "4.0.0"'), resolved)),
        ("branch pin", lambda: check_resolved(manifest, set_state("opencombine", branch="main", revision="8576f0d579b27020beccbccc3ea6844f3ddfc2c2"))),
        ("unknown extra pin", lambda: check_resolved(manifest, json.dumps(dict(res, pins=res["pins"] + [{"identity": "evil", "location": "https://example.com/evil", "state": {"version": "1.0.0", "revision": "0" * 40}}])))),
        ("no originHash", lambda: check_resolved(manifest, json.dumps({k: v for k, v in res.items() if k != "originHash"}))),
        ("exact: dependency pinned at another version", lambda: check_resolved(manifest, set_state("swift-secp256k1", version="0.25.2", revision="0" * 40))),
        ("transitive pin whose parent is not a dependency", lambda: check_resolved(manifest.replace("apple/swift-nio.git", "apple/swift-nio-renamed.git"), resolved)),
    ]
    return results, breaks


def live_checks():
    swift = shutil.which("swift")
    if not swift:
        return [("live: swift not found", ["swift toolchain missing"])]
    base = tempfile.mkdtemp(prefix="resolved-live-")
    out = []

    def prep(name, manifest_edit=None, resolved_edit=None):
        d = os.path.join(base, name)
        os.makedirs(os.path.join(d, "TelegramConcierge", "Resources"))
        for r in ("BundledSkills", "MCPBundles", "QuickSetup"):
            os.makedirs(os.path.join(d, "TelegramConcierge", "Resources", r))
        with open(os.path.join(d, "TelegramConcierge", "main.swift"), "w") as f:
            f.write("print(1)\n")
        m = open(os.path.join(ROOT, "Package.swift")).read()
        r = open(os.path.join(ROOT, "Package.resolved")).read()
        with open(os.path.join(d, "Package.swift"), "w") as f:
            f.write(manifest_edit(m) if manifest_edit else m)
        with open(os.path.join(d, "Package.resolved"), "w") as f:
            f.write(resolved_edit(r) if resolved_edit else r)
        return d

    def resolve(d, flag):
        p = subprocess.run([swift, "package", "resolve"] + ([FLAG] if flag else []), cwd=d,
                           capture_output=True, text=True, timeout=600)
        return p.returncode, (p.stdout + p.stderr)[-300:]

    def drop_parser(r):
        j = json.loads(r)
        j["pins"] = [p for p in j["pins"] if p["identity"] != "swift-argument-parser"]
        return json.dumps(j, indent=2)

    try:
        rc, txt = resolve(prep("ok"), True)
        out.append(("live: committed Package.resolved resolves with the flag", [] if rc == 0 else [txt]))
        add_dep = '        .package(url: "https://github.com/apple/swift-collections", from: "1.0.0"),\n'
        for n, (label, kw) in enumerate((
                ("a removed pin", {"resolved_edit": drop_parser}),
                ("a dependency added without updating Package.resolved",
                 {"manifest_edit": lambda m: m.replace("    dependencies: [\n", "    dependencies: [\n" + add_dep, 1)}))):
            rc, txt = resolve(prep(f"bad-{n}", **kw), True)
            out.append((f"live: {label} FAILS with the flag", [] if rc != 0 else ["resolved anyway: " + txt]))
            rc2, txt2 = resolve(prep(f"ctl-{n}", **kw), False)
            out.append((f"live (control): {label} resolves silently WITHOUT the flag", [] if rc2 == 0 else ["control failed: " + txt2]))
    finally:
        shutil.rmtree(base, ignore_errors=True)
    return out


def main(argv):
    results, breaks = static_checks()
    if "--live" in argv:
        results += live_checks()
    if "--checkouts" in argv:
        # Opt-in (needs the fetched packages, e.g. .build/checkouts after
        # `swift package resolve --force-resolved-versions`).
        checkouts = argv[argv.index("--checkouts") + 1]
        resolved = open(os.path.join(ROOT, "Package.resolved"), encoding="utf-8").read()
        results.append((f"every pin offers a manifest for Swift {RELEASE_TOOLS[0]}.{RELEASE_TOOLS[1]}",
                        check_checkout_tools(resolved, checkouts)))
        moved = json.loads(resolved)
        moved["pins"][0]["state"]["revision"] = "0" * 40
        breaks.append(("checkout at another revision than the pin", lambda: check_checkout_tools(json.dumps(moved), checkouts)))
    failed = 0
    for label, errs in results:
        print(f"{'✔' if not errs else '✖'} {label}" + ("" if not errs else " — " + "; ".join(map(str, errs))))
        failed += bool(errs)
    caught = 0
    for label, fn in breaks:
        bad = fn()
        print(f"{'✔' if bad else '✖'} break caught: {label}" + ("" if bad else " — NOT caught"))
        caught += bool(bad)
    if failed or caught != len(breaks):
        print(f"\nFAILED: {failed} check(s), {len(breaks) - caught} break(s) not caught")
        return 1
    print(f"\nresolved-versions: {len(results)} checks passed, {caught}/{len(breaks)} breaks caught")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
