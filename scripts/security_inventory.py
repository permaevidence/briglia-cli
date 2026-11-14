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
CLIENT_WATCHES = ("osv", "github-repo-advisories", "node-releases")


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
        if e["converges"] in ("startup", "bundle") and e["watch"] not in CLIENT_WATCHES:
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
# Hand-written entries (each with an evidence anchor in the code)
# ---------------------------------------------------------------------------

def hand_written():
    mcp = f"{SRC}/Services/MCPRegistry.swift"
    pdf = f"{SRC}/Resources/BundledSkills/pdf/SKILL.md"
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
        entry(id="host:weasyprint-native", group="S8 native libraries of the private Python venv", ecosystem=None,
              name="pango, cairo, gdk-pixbuf (WeasyPrint)", version=None, pin="Homebrew / distribution package",
              pin_kind="os-repo", owner=HOST, scope="runtime-host", source=need(pdf, "brew install pango"),
              watch="gap", gap="OS-owned native libraries loaded by the venv's WeasyPrint; covered by Homebrew / the distribution",
              exposure="renders agent-generated HTML to PDF"),
        entry(id="host:pdf-renderer-browser", group="S5 Browsers (Playwright target, PDF rendering)", ecosystem=None,
              name="Google Chrome / Chromium / Edge", version=None, pin="system install", pin_kind="unpinned",
              owner=HOST, scope="runtime-host", source=need(f"{SRC}/Resources/BundledSkills/pdf/render_pdf.py", "chrom"),
              watch="gap", gap="self-updates on macOS; on Linux only via the vendor's apt repo (not a distro security pocket)",
              exposure="loads untrusted web pages (Browse subagent) and renders generated HTML"),
        entry(id="host:libcurl-libxml2", group="S1 Linux system libraries for the static-Swift binary", ecosystem=None,
              name="libcurl4, libxml2", version=None, pin="distribution package", pin_kind="os-repo",
              owner=HOST, scope="runtime-host", source=need(get, "libcurl"), watch="gap",
              gap="OS-owned; covered by the distribution's security updates (doctor reports pending ones)",
              exposure="every HTTPS request Briglia makes on Linux"),
        entry(id="host:linux-media-tools", group="S2 Linux media tools installed system-wide", ecosystem=None,
              name="poppler-utils, imagemagick, ffmpeg, pandoc, libreoffice", version=None,
              pin="`sudo <apt-get|dnf|pacman> install`", pin_kind="os-repo", owner=HOST, scope="runtime-host",
              source=need(tc, "installLinuxPackage"), watch="gap",
              gap="OS-owned; covered by the distribution's security updates (doctor reports pending ones)",
              exposure="parses untrusted media/PDF/documents"),
        entry(id="host:libreoffice-cask", group="S3 Homebrew formulae Briglia installs (macOS)", ecosystem="Homebrew",
              name="libreoffice (cask)", version=None, pin="brew cask at install time", pin_kind="unpinned",
              owner=HOST, scope="runtime-host", source=need(tc, "libreoffice"), watch="gap",
              gap="cask; Briglia never upgrades it (report-only)", exposure="parses untrusted Office documents"),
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
             + userdata_toolchain() + workflows() + hand_written())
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
