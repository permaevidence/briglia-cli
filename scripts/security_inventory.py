#!/usr/bin/env python3
"""Machine-readable dependency inventory (security auto-update plan, Phase 0).

Writes security/dependencies.json: every dependency Briglia compiles in,
installs, downloads or relies on, with ecosystem, version/pin, source, owner
and whether the daily watch job (scripts/security_watch.py) can check it.

Generated FROM THE SOURCES so it cannot silently drift:
  * Package.resolved                         Swift packages (compiled in)
  * Resources/MCPBundles/playwright lockfile  managed Playwright npm tree (transitive)
  * AgentMailInstaller.swift                  pinned AgentMail CLI version + hashes (private copy)
  * NodeRuntime.swift                         pinned private Node version + hashes
  * Resources/PythonEnv/requirements.lock     the private Python venv (every locked version)
  * ToolchainService.swift installSpecs       Homebrew formulae
  * PythonRuntime.swift maximumMinor          Homebrew python@3.<max> (macOS, only when no usable Python)
  * UserdataToolchain.swift packages          userdata (apt-sourced) toolchain
  * .github/workflows/*.yml                   pinned GitHub Actions + build containers
plus a short list of hand-written entries (Node, OS tools, browsers,
skill-only Python packages) that each name an EVIDENCE anchor: a string that
must still exist in a named source file. If the code behind an entry changes
(the anchor disappears) generation fails, so the entry gets reviewed.

Deterministic: no timestamps, sorted output. Standard library only.

Usage:
  security_inventory.py            regenerate security/dependencies.json
  security_inventory.py --check    exit 1 if the committed file differs from a fresh generation
  security_inventory.py --stdout   print the generated JSON
"""
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "security", "dependencies.json")
SRC = "TelegramConcierge"

# owner values
PRIVATE = "briglia-private"   # lives only in Briglia's own directories; exact pin allowed
SHARED = "shared"             # a public entry point (~/.local/bin, ~/.local/node) others may use
HOST = "user-os"              # installed/updated by the user or the OS; Briglia's version is a minimum
BUILD = "build"               # used only to build/release Briglia (CI); not on users' machines


class InventoryError(Exception):
    pass


def read(rel):
    path = os.path.join(ROOT, rel)
    try:
        with open(path, encoding="utf-8") as f:
            return f.read()
    except OSError as e:
        raise InventoryError(f"cannot read {rel}: {e}")


def need(rel, needle):
    """Evidence anchor: `needle` must occur in `rel`, else the entry is stale."""
    if needle not in read(rel):
        raise InventoryError(f"evidence anchor gone: {rel!r} no longer contains {needle!r} — review the inventory entry")
    return f"{rel}: {needle}"


CONVERGES = ("startup", "bundle", "user-started", "never")
CLIENT_WATCHES = ("osv", "github-repo-advisories", "node-releases",
                  "chrome-for-testing", "ffmpeg-security", "libreoffice-tdf")
# Plan v7.11 §34.2: a pack of data only (fonts) has no advisory source; it is
# accepted only for an exposure `briglia-output` pack with no executable member.
INERT = "inert-data"


def entry(**kw):
    base = {
        "id": None, "group": None, "ecosystem": None, "name": None, "version": None,
        "pin": None, "pin_kind": None, "owner": None, "scope": None, "source": None,
        "watch": None, "gap": None, "exposure": None, "converges": None,
    }
    unknown = set(kw) - set(base)
    if unknown:
        raise InventoryError(f"unknown entry keys {sorted(unknown)}")
    base.update(kw)
    if base["converges"] is None:
        base["converges"] = default_converges(base)
    for k in ("id", "group", "name", "pin_kind", "owner", "scope", "source", "watch", "converges"):
        if not base[k]:
            raise InventoryError(f"entry {base.get('id')!r} lacks {k}")
    if base["converges"] not in CONVERGES:
        raise InventoryError(f"entry {base['id']!r}: converges must be one of {CONVERGES}")
    check_client_pin(base)
    if base["watch"] == "gap" and not base["gap"]:
        raise InventoryError(f"entry {base['id']!r}: a coverage gap needs a reason")
    if base["watch"] in ("osv", "osv-package") and not (base["ecosystem"] and base["version"]):
        raise InventoryError(f"entry {base['id']!r}: an OSV-watched entry needs ecosystem and exact version")
    return base


def default_converges(e):
    """How a pin reaches clients (plan v21 §7.8, §7.9.6)."""
    if e["owner"] == BUILD or e["owner"] == HOST or e["owner"] == SHARED:
        return "never"
    if e["scope"] == "compiled-in":
        return "bundle"
    return None   # a briglia-private runtime entry must say it explicitly


def check_client_pin(e):
    """Drift check (plan v21 §7.8/§7.9.6): a Briglia-private exact pin must
    converge to clients and be covered by the watch and the release gate."""
    if e["owner"] == PRIVATE and e["pin_kind"] == "exact":
        if e["converges"] == "never":
            raise InventoryError(f"entry {e['id']!r}: a briglia-private exact pin with converges: never would go stale on clients")
        if e["converges"] in ("startup", "bundle") and e["watch"] not in CLIENT_WATCHES + (INERT,):
            raise InventoryError(f"entry {e['id']!r}: a client-delivered pin must be watched by {CLIENT_WATCHES}, not {e['watch']!r}")


def github_name(url):
    m = re.match(r"^https://(github\.com/[^/]+/[^/]+?)(?:\.git)?/?$", url)
    if not m:
        raise InventoryError(f"not a GitHub URL: {url}")
    return m.group(1)


# ---------------------------------------------------------------------------
# Generated sections
# ---------------------------------------------------------------------------

def swift_packages():
    data = json.loads(read("Package.resolved"))
    if data.get("version") != 3:
        raise InventoryError("Package.resolved: expected version 3")
    out = []
    for pin in data.get("pins", []):
        state = pin.get("state") or {}
        if pin.get("kind") != "remoteSourceControl" or not state.get("revision") or not state.get("version"):
            raise InventoryError(f"Package.resolved pin {pin.get('identity')!r} is not an exact versioned remote pin")
        out.append(entry(
            id=f"swift:{pin['identity']}", group="B2 Swift packages (compiled in)",
            ecosystem="SwiftURL", name=github_name(pin["location"]), version=state["version"],
            pin=f"revision {state['revision']}", pin_kind="exact", owner=PRIVATE, scope="compiled-in",
            source="Package.resolved", watch="osv",
            exposure="compiled into the signed binary; reaches users only through a Briglia release"))
    return out


# C libraries that a pinned Swift package carries inside itself. They have no
# pin of their own: the revision follows the package version, so the table is
# keyed by it and generation FAILS when Package.resolved moves to a version
# that is not listed (the new vendored revision then gets looked up and
# reviewed: swift-nio-ssl `Sources/CNIOBoringSSL/hash.txt`, swift-secp256k1
# `vendir.lock.yml`).
VENDORED_IN_SWIFT_PACKAGES = {
    # BoringSSL has no releases and no advisory feed of its own that matches a
    # revision; what reaches us is the carrying package, so the watch reads
    # that repository's published advisories (in addition to the OSV watch of
    # the swift:swift-nio-ssl entry).
    "swift-nio-ssl": {
        "id": "vendored:boringssl:swift-nio-ssl", "name": "apple/swift-nio-ssl",
        "label": "BoringSSL (CNIOBoringSSL), a second copy next to the one inside swift-crypto",
        "upstream_version": None,
        "revisions": {"2.37.6": "8eb25be6fa18d475291122887a7bccd3762ff236"},
        "exposure": "TLS for the phone channel's relay connections (experimental, off by default)",
    },
    # libsecp256k1 does have releases; the watch reads its own repository.
    "swift-secp256k1": {
        "id": "vendored:libsecp256k1:swift-secp256k1", "name": "bitcoin-core/secp256k1",
        "label": "libsecp256k1",
        "upstream_version": {"0.25.1": "0.7.1"},
        "revisions": {"0.25.1": "1a53f4961f337b4d166c25fce72ef0dc88806618"},
        "exposure": "signatures and key agreement of the phone channel (experimental, off by default)",
    },
}


def vendored_in_swift_packages():
    data = json.loads(read("Package.resolved"))
    versions = {pin["identity"]: (pin.get("state") or {}).get("version") for pin in data.get("pins", [])}
    out = []
    for package, spec in sorted(VENDORED_IN_SWIFT_PACKAGES.items()):
        version = versions.get(package)
        if version is None:
            continue   # the package is not a dependency (any more)
        revision = spec["revisions"].get(version)
        if not revision:
            raise InventoryError(
                f"{package} {version}: the vendored library's revision is not recorded in "
                "VENDORED_IN_SWIFT_PACKAGES; look it up in the pinned checkout and add it")
        upstream = (spec["upstream_version"] or {}).get(version) if spec["upstream_version"] else version
        if not upstream:
            raise InventoryError(f"{package} {version}: the vendored library's upstream version is not recorded")
        out.append(entry(
            id=spec["id"], group="B2 Swift packages (compiled in)", ecosystem=None, name=spec["name"],
            version=upstream, pin=f"{spec['label']} at revision {revision}, as vendored by {package} {version}",
            pin_kind="exact", owner=PRIVATE, scope="compiled-in", source="Package.resolved",
            watch="github-repo-advisories", converges="bundle", exposure=spec["exposure"]))
    return out


def playwright_tree():
    rel = f"{SRC}/Resources/MCPBundles/playwright/package-lock.json"
    lock = json.loads(read(rel))
    if lock.get("lockfileVersion") != 3:
        raise InventoryError(f"{rel}: expected lockfileVersion 3")
    out = []
    for path, pkg in sorted(lock.get("packages", {}).items()):
        if path == "":
            continue
        if not path.startswith("node_modules/"):
            raise InventoryError(f"{rel}: unexpected package path {path!r}")
        name = path.split("node_modules/")[-1]
        version, integrity = pkg.get("version"), pkg.get("integrity", "")
        if not version or not integrity.startswith("sha512-"):
            raise InventoryError(f"{rel}: {name} lacks an exact version or sha512 integrity")
        out.append(entry(
            id=f"npm:playwright-tree:{name}", group="B3 managed Playwright MCP (npm tree)",
            ecosystem="npm", name=name, version=version, pin=integrity, pin_kind="exact",
            owner=PRIVATE, scope="runtime-managed", source=rel, watch="osv", converges="startup",
            exposure="installed with npm ci --ignore-scripts into ~/.local/share/briglia/mcp/playwright-<hash>; drives a browser on untrusted web pages"
                     + ("; PRERELEASE build" if "-" in version else "")))
    return out


def agentmail():
    rel = f"{SRC}/Services/AgentMailInstaller.swift"
    text = read(rel)
    m = re.search(r'static let pinnedVersion = "([^"]+)"', text)
    if not m:
        raise InventoryError(f"{rel}: pinnedVersion not found")
    hashes = re.findall(r'"([a-z0-9_]+-[a-z0-9_-]+)":\s+"([0-9a-f]{64})"', text)
    if len(hashes) < 4:
        raise InventoryError(f"{rel}: expected the per-target SHA-256 table")
    need(rel, "https://github.com/agentmail-to/agentmail-cli/releases/download/v")
    need(rel, "runtime/agentmail/")
    return [entry(
        id="github-release:agentmail-cli", group="B4 AgentMail CLI",
        ecosystem=None, name="agentmail-to/agentmail-cli", version=m.group(1),
        pin="compiled archive SHA-256 per target: " + ", ".join(f"{t}={h[:12]}" for t, h in sorted(hashes)),
        pin_kind="exact", owner=PRIVATE, scope="runtime-managed", source=rel, watch="github-repo-advisories",
        converges="startup",
        gap="no OSV ecosystem for a prebuilt GitHub-release binary; its own embedded (Rust) dependencies are not inventoried",
        exposure="private copy under ~/.local/share/briglia/runtime/agentmail (receipt, current link, hold); reached only through Briglia's own wrapper; parses email from the network; converges to the pin at startup after /upgrade"),
        entry(
        id="legacy:agentmail-public", group="B4 AgentMail CLI",
        ecosystem=None, name="~/.local/bin/agentmail (older Briglia)", version=None,
        pin="whatever an older Briglia left", pin_kind="unpinned", owner=SHARED, scope="runtime-host",
        source=need(rel, "legacyFindings"), watch="gap", converges="never",
        gap="inspect-only: Briglia never runs, repairs or removes it; doctor shows the manual removal commands",
        exposure="not used by Briglia any more")]


def node_runtime():
    rel = f"{SRC}/Services/NodeRuntime.swift"
    text = read(rel)
    m = re.search(r'static let pinnedVersion = "([0-9]+\.[0-9]+\.[0-9]+)"', text)
    if not m:
        raise InventoryError(f"{rel}: pinnedVersion not found")
    hashes = re.findall(r'"((?:darwin|linux)-(?:arm64|x64))":\s+"([0-9a-f]{64})"', text)
    if len(hashes) != 4:
        raise InventoryError(f"{rel}: expected the four per-platform SHA-256 entries")
    need(rel, "https://nodejs.org/dist/v")
    return [entry(
        id="runtime:node", group="U1 Node.js (private copy when no user Node >= the pin)", ecosystem=None,
        name="node", version=m.group(1),
        pin="compiled archive SHA-256 per platform: " + ", ".join(f"{p}={h[:12]}" for p, h in sorted(hashes)),
        pin_kind="exact", owner=PRIVATE, scope="runtime-managed", source=rel, watch="node-releases", converges="startup",
        gap="libraries bundled inside Node (OpenSSL, llhttp, zlib, …) are covered only through Node's own security releases",
        exposure="runs the managed Playwright MCP; a user Node >= the pin is used instead and never changed")]


LOCK_RE = re.compile(r"^([A-Za-z0-9][A-Za-z0-9._-]*)==([^\s;\\]+)(?:\s*;\s*([^\\]+?))?\s*\\?$")


def python_venv():
    rel = f"{SRC}/Resources/PythonEnv/requirements.lock"
    text = read(rel)
    rows = []
    for line in text.splitlines():
        if not line or line[:1] in " #":
            continue
        m = LOCK_RE.match(line.rstrip())
        if not m:
            raise InventoryError(f"{rel}: unexpected line {line[:60]!r}")
        rows.append((re.sub(r"[-_.]+", "-", m.group(1)).lower(), m.group(2), (m.group(3) or "").strip()))
    if not rows:
        raise InventoryError(f"{rel}: empty lock")
    out, seen = [], set()
    for name, version, marker in sorted(rows):
        key = (name, version)
        if key in seen:      # the same version under two markers is one watched identity
            continue
        seen.add(key)
        out.append(entry(
            id=f"pypi:venv:{name}=={version}", group="U4 private Python venv (universal hashed lock)",
            ecosystem="PyPI", name=name, version=version, pin="sha256 wheel hashes in the lock",
            pin_kind="exact", owner=PRIVATE, scope="runtime-managed", source=rel, watch="osv", converges="startup",
            exposure="installed with pip --require-hashes --no-deps --only-binary into ~/.local/share/briglia/runtime/python; "
                     "used by the document skills on untrusted files" + (f"; marker {marker}" if marker else "")))
    return out


def toolchain_specs():
    rel = f"{SRC}/Services/ToolchainService.swift"
    text = read(rel)
    block = re.search(r"private static let installSpecs: \[String: InstallSpec\] = \[(.*?)\n    \]", text, re.S)
    if not block:
        raise InventoryError(f"{rel}: installSpecs table not found")
    specs = re.findall(r'InstallSpec\(manager: "(\w+)", package: "([^"]+)"', block.group(1))
    if not specs:
        raise InventoryError(f"{rel}: installSpecs table is empty")
    out, seen = [], set()
    for manager, package in specs:
        if (manager, package) in seen:
            continue
        seen.add((manager, package))
        if manager == "brewFormula":
            # Plan v7.11 §34.2: Homebrew exists only on macOS, which is always a
            # pack platform (Apple silicon only); there the requirement doctor
            # offers packs (privatePack) and never these rows (§33.6).
            if mac_is_pack_platform():
                continue
            out.append(entry(
                id=f"brew:{package}", group="S3 Homebrew formulae Briglia installs (macOS)",
                ecosystem="Homebrew", name=package, version=None, pin="none (brew head at install time)",
                pin_kind="unpinned", owner=HOST, scope="runtime-host", source=rel, watch="gap",
                gap="version is whatever Homebrew installed; Briglia never upgrades it (report-only, plan D6)",
                exposure="parses untrusted media/PDF/documents"))
        elif manager == "pip":
            continue   # every Python package now comes from the private venv lock (python_venv)
        else:
            raise InventoryError(f"{rel}: unknown install manager {manager!r}")
    return out


def mac_is_pack_platform():
    need(f"{SRC}/Services/ToolchainService.swift", "if p == .macosArm64 { return true }")
    need(f"{SRC}/Services/ToolchainService.swift", "static func privatePack(for entryName: String")
    return any((p.get("platforms") or {}).get("macos-arm64", {}).get("provider") == "private" for p in packs_source()["packs"])


def homebrew_python():
    """macOS (owner, 2026-11-10): when no usable Python 3.11–3.<max> exists,
    a tools install the user starts installs Homebrew's python@3.<max>
    (PythonRuntime.homebrewPythonFormula, derived from maximumMinor)."""
    rel = f"{SRC}/Services/PythonRuntime.swift"
    lo = re.search(r"^\s*static let minimumMinor = (\d+)\s*$", read(rel), re.M)
    m = re.search(r"^\s*static let maximumMinor = (\d+)\s*$", read(rel), re.M)
    if not lo or not m:
        raise InventoryError(f"{rel}: static let minimumMinor / maximumMinor not found")
    formula = f"python@3.{m.group(1)}"
    # Plan v7.11 §34.2: every Homebrew Python path is gated on the python
    # pack not applying, and it applies on macOS.
    need(f"{SRC}/CLI/QuickSetup/QuickSetupEnvironment.swift", "packPythonApplies")
    if any(p["id"] == "python" and p["platforms"].get("macos-arm64", {}).get("provider") == "private" for p in packs_source()["packs"]):
        return []
    return [entry(
        id=f"brew:{formula}", group="S3 Homebrew formulae Briglia installs (macOS)", ecosystem="Homebrew",
        name=formula, version=None, pin="none (brew head at install time)", pin_kind="unpinned", owner=HOST,
        scope="runtime-host", source=need(rel, "homebrewPythonFormula"), watch="gap",
        gap=f"installed only by a tools install the user starts, and only when no usable Python 3.{lo.group(1)}–3.{m.group(1)} exists; "
            "Briglia never upgrades it (report-only, plan D6)",
        exposure="base interpreter of the private Python venv (the document skills open untrusted files)")]


def userdata_toolchain():
    rel = f"{SRC}/Services/UserdataToolchain.swift"
    text = read(rel)
    specs = re.findall(r'PackageSpec\(key: "([^"]+)",\s*apt: \[([^\]]*)\].*?optional: (true|false)\)', text, re.S)
    if not specs:
        raise InventoryError(f"{rel}: packages table not found")
    out = []
    for key, apt, optional in specs:
        for pkg in re.findall(r'"([^"]+)"', apt):
            out.append(entry(
                id=f"deb:userdata:{pkg}", group="B5 userdata toolchain (Ubuntu Touch / Debian-family prefix)",
                ecosystem="Debian/Ubuntu (device sources)", name=pkg, version=None,
                pin="the device's configured apt sources at install/upgrade time; recorded in toolchain/installed-packages.json",
                pin_kind="os-repo", owner=PRIVATE, scope="runtime-managed", source=rel, watch="gap",
                gap="version comes from the device's apt repository (unknown here); not scheduled — `briglia toolchain upgrade` only; whether the sources include the -security pocket is unverified",
                converges="user-started",
                exposure=("optional; " if optional == "true" else "") + "parses untrusted media/documents; prefix is private but wrappers are published in ~/.local/bin"))
    return out


ACTION_RE = re.compile(r"uses: ([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)@([0-9a-f]{40})(?:\s*#\s*v?([0-9][^\s]*))?")
CONTAINER_RE = re.compile(r"^\s*container: (\S+)", re.M)


def workflows():
    out, seen = [], set()
    wdir = os.path.join(ROOT, ".github", "workflows")
    for fname in sorted(os.listdir(wdir)):
        if not fname.endswith(".yml"):
            continue
        rel = f".github/workflows/{fname}"
        text = read(rel)
        for name, sha, tag in ACTION_RE.findall(text):
            key = ("action", name, sha)
            if key in seen:
                continue
            seen.add(key)
            out.append(entry(
                id=f"action:{name}@{sha[:12]}", group="CI GitHub Actions (build/release only)",
                ecosystem="GitHub Actions", name=name, version=tag or None, pin=f"commit {sha}",
                pin_kind="exact", owner=BUILD, scope="build", source=rel,
                # OSV does not version-match this ecosystem (verified 2026-10-23: a version
                # query for tj-actions/changed-files 45.0.7 returns nothing although
                # GHSA-mrrh-fwg8-r2c3 affects it): query the package, evaluate ranges locally.
                watch="osv-package" if tag else "gap", gap=None if tag else "pinned by SHA without a version comment",
                exposure="runs in Briglia's CI/release pipeline"))
        for image in CONTAINER_RE.findall(text):
            key = ("container", image)
            if key in seen:
                continue
            seen.add(key)
            digest = "@sha256:" in image
            out.append(entry(
                id=f"container:{image[:40]}", group="CI build containers (build/release only)",
                ecosystem=None, name=image.split("@")[0], version=None, pin=image,
                pin_kind="digest" if digest else "tag", owner=BUILD, scope="build", source=rel, watch="gap",
                gap="Swift toolchain image: no OSV coverage; the static Swift stdlib it links ships in the Linux binary"
                    + ("" if digest else "; referenced by a MOVABLE tag"),
                exposure="builds the release binaries" if digest else "CI test runs only"))
    return out


# ---------------------------------------------------------------------------
# Private toolchain packs (plan §5.4 as amended by v7.11 §34.2)
# ---------------------------------------------------------------------------

PACKS_REL = "packs/packs.json"
_PACKS = {}


def packs_source():
    if "doc" not in _PACKS:
        try:
            _PACKS["doc"] = json.loads(read(PACKS_REL))
        except ValueError as e:
            raise InventoryError(f"{PACKS_REL}: not JSON: {e}")
    return _PACKS["doc"]


# How each pack is watched. A pack missing here fails generation: a new pack
# cannot ship unlisted (§34.2).
PACK_WATCH = {
    "ripgrep": {"watch": "github-repo-advisories", "name": "BurntSushi/ripgrep", "ecosystem": None},
    "pandoc": {"watch": "osv", "name": "pandoc", "ecosystem": "Hackage"},
    "python": {"watch": "osv", "name": "https://github.com/python/cpython", "ecosystem": "GIT"},
    "ffmpeg": {"watch": "ffmpeg-security", "name": "ffmpeg", "ecosystem": None},
    "chrome-headless-shell": {"watch": "chrome-for-testing", "name": "chrome-headless-shell", "ecosystem": None},
    "chromium": {"watch": "chrome-for-testing", "name": "chromium (Chrome for Testing)", "ecosystem": None},
    "libreoffice": {"watch": "libreoffice-tdf", "name": "libreoffice", "ecosystem": None},
    "fonts": {"watch": INERT, "name": "fonts", "ecosystem": None},
}


INERT_CHECK = "inert: every placed member is a regular file without an execute bit (no link, no device)"


def pack_is_inert(pack):
    """Plan v7.11 §34.2: a briglia-output pack every private artifact of
    which carries the pin-time inertCheck of `toolchain_pins.py --bump`."""
    if pack.get("exposure") != "briglia-output":
        return False
    arts = [a for plat in (pack.get("platforms") or {}).values() if plat.get("provider") == "private" for a in plat.get("artifacts") or []]
    return bool(arts) and all(a.get("inertCheck") == INERT_CHECK for a in arts)


def toolpacks():
    src = packs_source()
    out = []
    for pack in src.get("packs", []):
        pid = pack.get("id")
        private = sorted(p for p, v in (pack.get("platforms") or {}).items() if v.get("provider") == "private")
        if not private:
            continue
        rule = PACK_WATCH.get(pid)
        if rule is None:
            raise InventoryError(f"{PACKS_REL}: pack {pid!r} has no watch rule in security_inventory.PACK_WATCH — decide how it is watched")
        if rule["watch"] == INERT and not pack_is_inert(pack):
            raise InventoryError(f"{PACKS_REL}: pack {pid!r} is watched as inert data but is not a briglia-output pack of plain files")
        kw = dict(
            id=f"toolpack:{pid}", group="T1 private toolchain packs (pinned, compiled in)",
            ecosystem=rule["ecosystem"], name=rule["name"], version=pack.get("version"),
            pin=f"compiled pin table (packs.json → PackPins.generated.swift), SHA-256 per artifact; private on {', '.join(private)}",
            pin_kind="exact", owner=PRIVATE, scope="runtime-managed", source=PACKS_REL, watch=rule["watch"],
            converges="bundle",
            exposure=f"{pack.get('exposure')}; {pack.get('licence', '')[:80]}; installed under ~/.local/share/briglia-packs at first use or setup")
        if rule["watch"] == INERT:
            kw["gap"] = "fonts only (no executable member); a font-parser bug is the renderer's advisory, watched there"
        out.append(entry(**kw))
    return out


PACK_LOCK_RE = re.compile(r"^([A-Za-z0-9][A-Za-z0-9._-]*)==(\S+) --hash=sha256:[0-9a-f]{64}$")


def python_pack_locks():
    out, seen = [], {}
    for plat in ("macos-arm64", "linux-arm64", "linux-x64"):
        rel = f"packs/python/{plat}.lock"
        text = read(rel)
        if not text.startswith("# briglia-python-pack-lock v1\n"):
            raise InventoryError(f"{rel}: not a python pack lock")
        for line in text.splitlines():
            if not line or line.startswith("#"):
                continue
            m = PACK_LOCK_RE.match(line)
            if not m:
                raise InventoryError(f"{rel}: unexpected line {line[:60]!r}")
            seen.setdefault((re.sub(r"[-_.]+", "-", m.group(1)).lower(), m.group(2)), []).append(plat)
    if not seen:
        raise InventoryError("python pack locks are empty")
    for (name, version), plats in sorted(seen.items()):
        out.append(entry(
            id=f"pypi:pack:{name}=={version}", group="T2 python pack (per-platform hashed locks)",
            ecosystem="PyPI", name=name, version=version, pin="sha256 wheel hash in the pack lock",
            pin_kind="exact", owner=PRIVATE, scope="runtime-managed", source=f"packs/python/{plats[0]}.lock", watch="osv",
            converges="bundle",
            exposure=f"python pack ({', '.join(plats)}); the skills open untrusted files with it"))
    return out


def macapps():
    src = f"{SRC}/Services/ToolPacks/MacApps/MacAppSource.swift"
    text = read(src)
    m = re.search(r'LibreOffice_(\d+\.\d+\.\d+\.\d+)_MacOS_aarch64\.dmg', text)
    v = re.search(r'version: "(\d+\.\d+\.\d+\.\d+)"', text)
    if not m or not v or m.group(1) != v.group(1):
        raise InventoryError(f"{src}: the pinned LibreOffice disk image and its version were not found (or disagree)")
    return [
        entry(id="macapp:libreoffice-installer", group="T3 official macOS apps Briglia installs when missing",
              name="libreoffice", version=v.group(1), pin="exact size and SHA-256 of the TDF disk image, TDF Team ID and notarization",
              pin_kind="exact", owner=PRIVATE, scope="runtime-managed", source=need(src, "LibreOffice_"),
              watch="libreoffice-tdf", converges="bundle",
              exposure="installed into ~/Applications when no verified LibreOffice exists; the user's app afterwards"),
        entry(id="host:macapp:google-chrome", group="T3 official macOS apps Briglia installs when missing",
              name="Google Chrome", version=None, pin="Google's current stable build at install time (size range, Google Team ID, notarization)",
              pin_kind="unpinned", owner=HOST, scope="runtime-host", source=need(src, "dl.google.com"), watch="gap",
              gap="the user's self-updating app after installation; a safe-minimum notice is planned with the signed advisory's app floors (after the release)",
              exposure="Browse visits untrusted sites with it"),
        entry(id="host:macapp:libreoffice", group="T3 official macOS apps Briglia installs when missing",
              name="LibreOffice (the user's own)", version=None, pin="whatever the user installed", pin_kind="unpinned",
              owner=HOST, scope="runtime-host", source=need(f"{SRC}/Services/ToolPacks/MacApps/MacAppDetection.swift", "MacAppFloors"),
              watch="gap", gap="covered on the user's Mac by the signed local-tools advisory's macOS LibreOffice vendor identity",
              exposure="converts untrusted Office documents"),
    ]


# ---------------------------------------------------------------------------
# Hand-written entries (each with an evidence anchor in the code)
# ---------------------------------------------------------------------------

def linux_layer_one():
    """Plan v7.11 §34.2: exactly what Linux setup installs with the package
    manager (`LinuxPackageMap.layerOne`, consumed by Quick Setup's system jobs)."""
    rel = f"{SRC}/Services/LinuxPackageMap.swift"
    m = re.search(r"static let layerOne = \[([^\]]*)\]", read(rel))
    names = re.findall(r'"([^"]+)"', m.group(1)) if m else []
    if not names:
        raise InventoryError(f"{rel}: layerOne not found")
    deb = {"poppler": "poppler-utils", "xz": "xz-utils"}
    return ", ".join(deb.get(n, n) for n in names) + " (Linux Layer 1)"


def hand_written():
    mcp = f"{SRC}/Services/MCPRegistry.swift"
    get = "scripts/get-briglia.sh"
    tc = f"{SRC}/Services/ToolchainService.swift"
    upg = f"{SRC}/CLI/UpgradeService.swift"
    rows = [
        entry(id="briglia:binary", group="B1 Briglia binary + resource bundle", name="briglia",
              version=None, pin="Ed25519-signed release envelope, anti-rollback sequence floor",
              pin_kind="exact", owner=PRIVATE, scope="runtime-managed", converges="user-started",
              source=need(upg, "manifest.sig.json"),
              watch="gap", gap="the vehicle for every pin above; its advisories are ours (no external feed)",
              exposure="updated only by `briglia upgrade` / `/upgrade` today"),
        entry(id="host:libcurl-libxml2", group="S1 Linux system libraries for the static-Swift binary", ecosystem=None,
              name="libcurl4, libxml2", version=None, pin="distribution package", pin_kind="os-repo",
              owner=HOST, scope="runtime-host", source=need(get, "libcurl"), watch="gap",
              gap="OS-owned; covered by the distribution's security updates (doctor reports pending ones)",
              exposure="every HTTPS request Briglia makes on Linux"),
        entry(id="host:linux-media-tools", group="S2 Linux media tools installed system-wide", ecosystem=None,
              name=linux_layer_one() + "; the Chromium and LibreOffice packs' system libraries", version=None,
              pin="`sudo <apt-get|dnf|pacman> install`", pin_kind="os-repo", owner=HOST, scope="runtime-host",
              source=need(f"{SRC}/CLI/QuickSetup/QuickSetupEnvironment.swift", "var logical = status.layerOneMissing"), watch="gap",
              gap="OS-owned; covered by the distribution's security updates (doctor reports pending ones)",
              exposure="parses untrusted media/PDF/documents"),
        entry(id="host:os-tools", group="S4 OS tools Briglia invokes", ecosystem=None,
              name="python3, git, rg, sudo, zip, unzip, tar, systemctl/loginctl, caffeinate/systemd-inhibit",
              version=None, pin="OS / Xcode CLT / Homebrew", pin_kind="os-repo", owner=HOST, scope="runtime-host",
              source=need(f"{SRC}/Services/MindExportService.swift", "unzip"), watch="gap",
              gap="OS-owned; zip/unzip/tar handle imported archives", exposure="archives, VCS, shell"),
        entry(id="host:ubuntu-touch-rootfs", group="S6 Ubuntu Touch root filesystem", ecosystem=None,
              name="UBports system image", version=None, pin="UBports OTA", pin_kind="os-repo", owner=HOST,
              scope="runtime-host", source=need(f"{SRC}/CLI/ServiceCommand.swift", "isUbuntuTouch"), watch="gap",
              gap="read-only rootfs; updated only by UBports OTA", exposure="everything on the phone"),
        entry(id="user:mcp-lsp-servers", group="S7 user-configured MCP/LSP servers and agent-installed code",
              ecosystem=None, name="mcp.json / LSP commands", version=None, pin="user's choice (often @latest)",
              pin_kind="unpinned", owner=HOST, scope="runtime-host",
              source=need(f"{SRC}/Services/MCPRegistry.swift", "mcp.json"), watch="gap",
              gap="user-managed; no finite Briglia pin list exists", exposure="arbitrary"),
    ]
    return rows


def generate():
    comps = (swift_packages() + vendored_in_swift_packages() + playwright_tree() + agentmail() + node_runtime() + python_venv() + toolchain_specs() + homebrew_python()
             + userdata_toolchain() + workflows() + hand_written() + toolpacks() + python_pack_locks() + macapps())
    ids = [c["id"] for c in comps]
    dup = sorted({i for i in ids if ids.count(i) > 1})
    if dup:
        raise InventoryError(f"duplicate ids: {dup}")
    comps.sort(key=lambda c: (c["group"], c["id"]))
    return {
        "schema": 1,
        "generated_by": "scripts/security_inventory.py (do not edit by hand; run it and commit the result)",
        "owners": {
            PRIVATE: "only in Briglia's own directories; an exact pin is allowed",
            SHARED: "a public entry point (~/.local/bin, ~/.local/node, shared python3) others may use; Briglia's version is a minimum",
            HOST: "installed/updated by the user or the OS; Briglia never downgrades or replaces it",
            BUILD: "used only in Briglia's CI/release pipeline",
        },
        "watch": {
            "osv": "exact version checked daily against OSV (scripts/security_watch.py)",
            "osv-package": "all OSV advisories of the package fetched daily; affected ranges evaluated by the watch itself (OSV does not version-match this ecosystem)",
            "github-repo-advisories": "checked daily against the upstream repository's published GitHub security advisories",
            "node-releases": "the exactly pinned Node checked daily against its own line's security releases and end of life (nodejs.org index + release schedule) and the Node Security WG core advisories",
            "gap": "cannot be checked automatically today; listed in the watch job's coverage-gap issue",
            "chrome-for-testing": "the pin must be exactly Chrome for Testing's Stable version (last-known-good JSON), checked daily and at release (scripts/advisory_toolpacks.py)",
            "ffmpeg-security": "ffmpeg.org's security page: a newer release of the pin's line that fixes CVEs, checked daily and at release",
            "libreoffice-tdf": "The Document Foundation's advisory page: a fix on the pin's series above the pin, or a CVE fixed only on newer series, checked daily and at release",
            INERT: "data only (no executable member); not watched, listed in the coverage-gap issue",
        },
        "components": comps,
    }


def render(doc):
    return json.dumps(doc, indent=1, sort_keys=True, ensure_ascii=False) + "\n"


def main(argv):
    try:
        text = render(generate())
    except InventoryError as e:
        print(f"✖ inventory: {e}", file=sys.stderr)
        return 1
    if "--stdout" in argv:
        sys.stdout.write(text)
        return 0
    if "--check" in argv:
        try:
            with open(OUT, encoding="utf-8") as f:
                committed = f.read()
        except OSError:
            print(f"✖ {os.path.relpath(OUT, ROOT)} missing — run scripts/security_inventory.py and commit it", file=sys.stderr)
            return 1
        if committed != text:
            print(f"✖ {os.path.relpath(OUT, ROOT)} is stale — run scripts/security_inventory.py and commit the result", file=sys.stderr)
            return 1
        print(f"✔ dependency inventory current ({len(json.loads(text)['components'])} components)")
        return 0
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "w", encoding="utf-8") as f:
        f.write(text)
    print(f"wrote {os.path.relpath(OUT, ROOT)} ({len(json.loads(text)['components'])} components)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
