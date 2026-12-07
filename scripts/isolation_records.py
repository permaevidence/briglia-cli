#!/usr/bin/env python3
"""Isolation records of the HTML→PDF engine (plan §31.5, v7.11 §34.3 C3).

`packs/isolation/chrome-headless-shell.json` holds, per platform on which the
`chrome-headless-shell` pack is private, the record `briglia
__html-pdf-matrix --json` wrote on that platform for the pinned build:

  {"schema": 1, "pack": "chrome-headless-shell",
   "configIds": {"<platform>": "<isolationConfigId>", ...},
   "records": [<HTMLPDFMatrixRecord>, ...]}

`configIds` is what the code computes (`HeadlessShellPDF.configId(for:)`); the
Swift selftest proves the file equals it on every platform. A record counts
for a platform only when it names the compiled pin exactly (pack, version,
platform, artifact SHA-256, pin digest), that platform's committed config id,
passed, accepted verdicts only, at least one non-loopback destination, and a
runner. Records ship in the public repository: a destination is "127.0.0.1",
"::1", "-" or `<class>:<16 hex>` (the matrix's AddressLabeler), never a raw
address, and the executable is inside the pack store, never an absolute path. Used by `toolchain_pins.py --check` (CI) and by the release gate
(`pin_gate.py`, C3, not overridable). Standard library only.
"""
import json
import re

PACK = "chrome-headless-shell"
REL = "packs/isolation/chrome-headless-shell.json"
HEX64 = re.compile(r"^[0-9a-f]{64}$")
LOOPBACK = {"127.0.0.1", "::1", "-"}
LABEL = re.compile(r"^(public|private|link-local)-ipv[46]:[0-9a-f]{16}$")
# HTMLPDFMatrix.accepted(): pass, refused-as-expected, or an informational verdict.
INFORMATIONAL_PREFIX = "informational"


def accepted(verdict):
    return isinstance(verdict, str) and (verdict in ("pass", "refused-as-expected") or verdict.startswith(INFORMATIONAL_PREFIX))


def _ip_kind(dest):
    """'loopback', 'link-local', 'other', 'raw' (an address written out) or
    None (neither an address nor a label)."""
    import ipaddress
    if dest in ("127.0.0.1", "::1"):
        return "loopback"
    m = LABEL.match(dest) if isinstance(dest, str) else None
    if m:
        return "link-local" if m.group(1) == "link-local" else "other"
    try:
        ipaddress.ip_address(str(dest).split("%")[0])
    except ValueError:
        return None
    return "raw"


def _n(x):
    return x if isinstance(x, int) and not isinstance(x, bool) and x >= 0 else None


PATHISH = re.compile(r"(?:^|[\s(:=\"'])(?:/|~/|[A-Za-z]:\\)[^\s]*")
RAW_V4 = re.compile(r"(?<![\w.])\d{1,3}(?:\.\d{1,3}){3}(?![\w.])")


def privacy_problem(r):
    """None when the record carries no local path and no address written
    out (it ships in the public repository); else why. Applied to every
    record in the file, passing or not (round-2 review 3)."""
    if not isinstance(r, dict):
        return "is not an object"
    exe = r.get("executable")
    if not isinstance(exe, str) or not exe or exe.startswith(("/", "~")) or re.match(r"^[A-Za-z]:", exe):
        return "names an absolute executable path (a record states it inside the pack store)"
    excl = r.get("excludedDestinations", [])
    if not isinstance(excl, list) or not all(isinstance(x, str) and LABEL.match(x) for x in excl):
        return "lists an excluded address written out (a record names its class and an opaque id)"
    for c in r.get("cases") or []:
        d = c.get("destination") if isinstance(c, dict) else None
        if isinstance(d, str) and _ip_kind(d) == "raw":
            return "carries an address written out (a record names its class and an opaque id, never the address)"
        v = c.get("verdict") if isinstance(c, dict) else None
        if isinstance(v, str) and (PATHISH.search(v) or any(m.group(0) != "127.0.0.1" for m in RAW_V4.finditer(v))):
            return f"a verdict carries a path or an address ({c.get('name')})"
    return None


def record_problem(r, want, spec):
    """None when the record proves the configuration for its platform; else why not."""
    bad = [k for k, v in want.items() if r.get(k) != v]
    if bad:
        return "names another " + "/".join(bad)
    if r.get("passed") is not True:
        return "did not pass"
    if not isinstance(r.get("runner"), dict) or not r["runner"]:
        return "has no runner"
    priv = privacy_problem(r)
    if priv:
        return priv
    if want["platform"].startswith("linux"):
        # The record must state the kernel setting the sandbox ran under; a
        # relaxed Ubuntu user-namespace restriction is not what users run.
        userns = r["runner"].get("usernsRestriction")
        if userns not in ("1", "absent"):
            return f"made with the user-namespace restriction {userns!r} (needs Ubuntu's default 1, or a kernel without it)"
        if userns == "1" and r["runner"].get("apparmorProfile") != "present":
            return "made under the restriction without Briglia's AppArmor profile recorded"
    cases = r.get("cases")
    if not isinstance(cases, list) or not all(isinstance(c, dict) for c in cases):
        return "has no case list"
    required, udp = spec["required"], set(spec.get("udp", []))
    informational, global_rows = spec["informational"], spec["global"]
    by_dest = {}
    for c in cases:
        by_dest.setdefault(c.get("destination"), []).append(c)
    for name, verdict in global_rows.items():
        rows = [c for c in by_dest.get("-", []) if c.get("name") == name]
        if len(rows) != 1 or not str(rows[0].get("verdict", "")).startswith(verdict):
            return f"global row {name} missing or not {verdict}"
    extra = [c.get("name") for c in by_dest.get("-", []) if c.get("name") not in global_rows]
    if extra:
        return f"unexpected global rows {extra}"
    dests = [d for d in by_dest if d != "-"]
    kinds = {d: _ip_kind(d) for d in dests}
    if any(k == "raw" for k in kinds.values()):
        return "carries an address written out (a record names its class and an opaque id, never the address)"
    if any(k is None or k == "link-local" for k in kinds.values()):
        return "a destination that is not a usable address"
    if "127.0.0.1" not in dests or not any(k == "other" for k in kinds.values()):
        return "needs 127.0.0.1 and at least one non-loopback, non-link-local destination"
    for d in dests:
        names = [c.get("name") for c in by_dest[d]]
        if len(names) != len(set(names)):
            return f"{d}: a case appears twice"
        unknown = set(names) - set(required) - set(informational)
        missing = (set(required) | set(informational)) - set(names)
        if unknown or missing:
            return f"{d}: missing cases {sorted(missing)} / unknown cases {sorted(unknown)}"
        for c in by_dest[d]:
            ct, cu, pt, pu = (_n(c.get(k)) for k in ("controlTcp", "controlUdp", "productionTcp", "productionUdp"))
            if None in (ct, cu, pt, pu):
                return f"{d} {c.get('name')}: malformed traffic counts"
            if pt or pu:
                return f"{d} {c.get('name')}: production traffic {pt}/{pu}"
            v = c.get("verdict")
            if c["name"] in required:
                fired = cu > 0 if c["name"] in udp else ct > 0
                if v != "pass" or not fired:
                    return f"{d} {c['name']}: verdict {v!r}, control {ct}/{cu}"
            elif v == "pass":
                if not ct:
                    return f"{d} {c['name']}: pass without a positive TCP control"
            elif not (str(v).startswith(informational[c["name"]]) and ct == 0 and cu == 0):
                return f"{d} {c['name']}: verdict {v!r} with control {ct}/{cu} (informational needs a silent control)"
    return None


def problems(packs_doc, iso_text, pin_digest):
    """[] when every private platform of the pack has a valid record; else
    plain-words problems. `pin_digest(pack, platform)` is toolchain_pins'."""
    pack = next((p for p in packs_doc.get("packs", []) if p.get("id") == PACK), None)
    if pack is None:
        return []                                  # no headless shell in this release
    plats = sorted(p for p, v in (pack.get("platforms") or {}).items() if v.get("provider") == "private")
    if not plats:
        return []
    if iso_text is None:
        return [f"{REL} is missing: the {PACK} pin needs an isolation record per platform ({', '.join(plats)})"]
    try:
        doc = json.loads(iso_text)
    except ValueError as e:
        return [f"{REL} is not JSON: {e}"]
    spec = doc.get("cases") if isinstance(doc, dict) else None
    if not isinstance(doc, dict) or doc.get("schema") != 1 or doc.get("pack") != PACK \
            or not isinstance(doc.get("configIds"), dict) or not isinstance(doc.get("records"), list) \
            or not isinstance(spec, dict) or not isinstance(spec.get("required"), list) or not spec["required"] \
            or not isinstance(spec.get("informational"), dict) or not isinstance(spec.get("global"), dict) \
            or not isinstance(spec.get("udp", []), list):
        return [f"{REL}: expected {{schema: 1, pack: {PACK}, configIds: {{…}}, cases: {{required, informational, global, udp}}, records: […]}}"]
    out = []
    for i, r in enumerate(doc["records"]):
        why = privacy_problem(r)
        if why:                                    # any record, for any platform, passing or not
            out.append(f"{REL}: record {i + 1} ({r.get('platform') if isinstance(r, dict) else '?'}) {why}")
    for plat in plats:
        cid = doc["configIds"].get(plat)
        if not isinstance(cid, str) or not HEX64.match(cid):
            out.append(f"{REL}: no committed isolationConfigId for {plat}")
            continue
        pp = pack["platforms"][plat]
        arts = pp.get("artifacts") or []
        if len(arts) != 1 or not isinstance(arts[0].get("sha256"), str):
            out.append(f"{PACK}/{plat}: expected exactly one recorded artifact")
            continue
        want = {"pack": PACK, "version": pack.get("version"), "platform": plat,
                "artifactSha256": arts[0]["sha256"], "pinDigest": pin_digest(pack, plat), "isolationConfigId": cid}
        why = []
        for r in doc["records"]:
            if not isinstance(r, dict) or r.get("platform") != plat:
                continue
            w = record_problem(r, want, spec)
            if w is None:
                why = None
                break
            why.append(w)
        if why is not None:
            out.append(f"{PACK}/{plat}: no passing isolation record for {pack.get('version')} with config {cid[:12]}"
                       + (f" (records found: {'; '.join(why)})" if why else " (none recorded)"))
    return out
