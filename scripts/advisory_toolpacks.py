#!/usr/bin/env python3
"""Upstream feeds for the private toolchain's packs (plan v7.11 §34.3).

Parsers only: standard library, bounded reads, nothing from a feed executes.
Used by the daily watch (scripts/security_watch.py) and the release gate
(scripts/pin_gate.py, check C1). Three watch kinds:

  chrome-for-testing   Chrome for Testing's last-known-good JSON: the pin must
                       be exactly channels.Stable.version (plan §5.4, §31.6).
                       Blocker `cft-stable:<observed Stable>`.
  ffmpeg-security      https://ffmpeg.org/security.html: a newer release of the
                       pin's line (same N.M) that lists fixed CVEs.
                       Blocker `ffmpeg-behind:<release>`.
  libreoffice-tdf      TDF's advisory page ("Fixed in" versions per CVE): a
                       fix on the pin's series above the pin gives
                       `libreoffice-behind:<version>`; a CVE fixed only on
                       series newer than the pin's is an advisory-id blocker
                       (applicability unknown); fixes only on older series
                       are clear (the pin's series branched later).

Anything that cannot be fetched or does not parse exactly raises FeedError:
the gate exits 2, the watch reports a health problem; never "clear".
"""
import hashlib
import html
import http.client
import json
import re
import urllib.error
import urllib.request

CFT_URL = "https://googlechromelabs.github.io/chrome-for-testing/last-known-good-versions-with-downloads.json"
FFMPEG_URL = "https://ffmpeg.org/security.html"
TDF_URL = "https://www.libreoffice.org/security/"
MAX_PAGE = 8 * 1024 * 1024
MIN_FFMPEG_LINES = 5
WATCHES = ("chrome-for-testing", "ffmpeg-security", "libreoffice-tdf")

CFT_VERSION_RE = re.compile(r"^\d{1,5}\.\d{1,5}\.\d{1,6}\.\d{1,6}$")
FF_VERSION_RE = re.compile(r"^\d{1,3}\.\d{1,3}(?:\.\d{1,3})?$")
LO_PIN_RE = re.compile(r"^(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?:\.\d{1,3})?$")
LO_FIX_RE = re.compile(r"^(\d{1,3})\.(\d{1,3})\.(\d{1,3})$")
CVE_RE = re.compile(r"\bCVE-\d{4}-\d{4,7}\b")
TOKEN_RES = {
    "cft-stable": re.compile(r"^cft-stable:\d{1,5}\.\d{1,5}\.\d{1,6}\.\d{1,6}$"),
    "ffmpeg-behind": re.compile(r"^ffmpeg-behind:\d{1,3}\.\d{1,3}(?:\.\d{1,3})?$"),
    "libreoffice-behind": re.compile(r"^libreoffice-behind:\d{1,3}\.\d{1,3}\.\d{1,3}$"),
}


class FeedError(Exception):
    pass


def valid_token(t):
    return isinstance(t, str) and any(r.match(t) for r in TOKEN_RES.values())


def fetch(url, limit=MAX_PAGE, timeout=60, retries=2):
    """Raw bytes of a 200 answer (bounded); FeedError otherwise."""
    last = None
    for _ in range(retries + 1):
        req = urllib.request.Request(url, headers={"User-Agent": "briglia-security-watch"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                raw = r.read(limit + 1)
                if r.status != 200:
                    raise FeedError(f"{url}: HTTP {r.status}")
                if len(raw) > limit:
                    raise FeedError(f"{url}: larger than {limit} bytes")
                check_length(url, r.headers.get("Content-Length"), r.headers.get("Content-Encoding"), raw)
                return raw
        except urllib.error.HTTPError as e:
            last = f"HTTP {e.code}"
            if e.code < 500 and e.code != 429:
                break
        except (urllib.error.URLError, OSError, http.client.HTTPException) as e:
            # http.client.IncompleteRead: a chunked answer cut off mid-transfer
            # is a feed failure like any other (round-3 review 1).
            last = f"{type(e).__name__}: {str(e)[:200]}"
    raise FeedError(f"{url}: {last}")


def check_length(url, advertised, encoding, raw):
    """A body shorter (or longer) than its advertised length is a cut-off
    answer, never a feed (round-2 review 1)."""
    if advertised is None or (encoding or "identity").lower() != "identity":
        return
    try:
        n = int(advertised)
    except ValueError:
        raise FeedError(f"{url}: malformed Content-Length {advertised!r}")
    if n != len(raw):
        raise FeedError(f"{url}: incomplete answer ({len(raw)} of {n} bytes)")


def nums(v):
    return tuple(int(x) for x in v.split("."))


# ---------------------------------------------------------------- Chrome for Testing

def cft_stable(raw):
    """→ {"version", "timestamp", "sha256"} of channels.Stable."""
    try:
        d = json.loads(raw)
    except ValueError:
        raise FeedError("Chrome for Testing: not JSON")
    st = (d.get("channels") or {}).get("Stable") if isinstance(d, dict) and isinstance(d.get("channels"), dict) else None
    ver = st.get("version") if isinstance(st, dict) else None
    ts = d.get("timestamp") if isinstance(d, dict) else None
    if not isinstance(ver, str) or not CFT_VERSION_RE.match(ver):
        raise FeedError("Chrome for Testing: channels.Stable.version missing or not a.b.c.d")
    if not isinstance(ts, str) or not ts:
        raise FeedError("Chrome for Testing: top-level timestamp missing")
    return {"version": ver, "timestamp": ts, "sha256": hashlib.sha256(raw).hexdigest()}


def cft_blockers(pin, stable):
    """Exact equality only (§5.4: no dates, no 'newer is fine')."""
    return [] if pin == stable["version"] else [f"cft-stable:{stable['version']}"]


# ---------------------------------------------------------------- ffmpeg

def _heading_text(s):
    """The visible text of a heading element (attributes and inner tags dropped)."""
    return re.sub(r"\s+", " ", html.unescape(re.sub(r"<[^>]+>", "", s))).strip()


H2_RE = re.compile(r"<h2\b[^>]*>(.*?)</h2\s*>", re.I | re.S)
H3_RE = re.compile(r"<h3\b[^>]*>(.*?)</h3\s*>", re.I | re.S)


def ffmpeg_sections(raw, master=None):
    """→ {line "N.M": {release: [CVE, …]}} from the security page. `master`, a
    list, receives the CVEs fixed on git master and not yet in a release
    (reported, never a blocker)."""
    text = raw.decode("utf-8", "replace") if isinstance(raw, bytes) else raw
    if not re.search(r"</html\s*>\s*$", text, re.I):
        # A cut-off answer can parse cleanly and drop the oldest lines (round-1 review 3).
        raise FeedError("ffmpeg security page: incomplete (no closing </html>)")
    parts = H2_RE.split(text)
    out = {}
    for head, body in zip(parts[1::2], parts[2::2]):
        head = _heading_text(head)
        if head == "FFmpeg git master":
            if master is not None:
                master.extend(sorted(set(CVE_RE.findall(body))))
            continue
        m = re.fullmatch(r"FFmpeg (\d{1,3}\.\d{1,3})", head)
        if not m:
            # Completeness (plan v7.11 §34.3): an unrecognised section could
            # be the pinned line in a new layout, so nothing may clear.
            raise FeedError(f"ffmpeg security page: unrecognised section heading {head[:60]!r}")
        line = m.group(1)
        if line in out:
            raise FeedError(f"ffmpeg security page: line {line} listed twice")
        releases = {}
        subs = H3_RE.split(body)
        for rel, rbody in zip(subs[1::2], subs[2::2]):
            rel = _heading_text(rel)
            if not FF_VERSION_RE.match(rel) or not (rel == line or rel.startswith(line + ".")):
                raise FeedError(f"ffmpeg security page: release heading {rel!r} under line {line}")
            if rel in releases:
                raise FeedError(f"ffmpeg security page: release {rel} listed twice")
            cves = sorted(set(CVE_RE.findall(rbody)))
            if not cves:
                raise FeedError(f"ffmpeg security page: release {rel} lists no CVE")
            releases[rel] = cves
        if not releases:
            raise FeedError(f"ffmpeg security page: line {line} has no release")
        out[line] = releases
    if len(out) < MIN_FFMPEG_LINES:
        raise FeedError(f"ffmpeg security page: only {len(out)} release lines parsed")
    return out


def ffmpeg_evidence(sections, master):
    """The report line: release lines, and the git-master fixes not listed
    under any numbered release (round-2 review 6)."""
    released = {c for rels in sections.values() for cves in rels.values() for c in cves}
    only = sorted(set(master) - released)
    return (f"ffmpeg security page: {len(sections)} release lines; {len(set(master))} CVE(s) listed under git master, "
            f"{len(only)} of them in no numbered release" + (f" ({', '.join(only[:8])}{' …' if len(only) > 8 else ''})" if only else ""))


def ffmpeg_blockers(pin, sections):
    if not FF_VERSION_RE.match(pin or ""):
        raise FeedError(f"ffmpeg pin {pin!r} is not N.M[.P]")
    p = nums(pin)
    line = ".".join(str(x) for x in p[:2])
    if line not in sections and sections and p[:2] < min(nums(x) for x in sections):
        # The page lists lines newest first; one older than every line shown
        # may have been cut off, so its absence proves nothing.
        raise FeedError(f"ffmpeg security page: the pinned line {line} is older than every line listed")
    newer = [rel for rel in sections.get(line, {}) if nums(rel) + (0,) * (3 - len(nums(rel))) > p + (0,) * (3 - len(p))]
    if not newer:
        return []
    return [f"ffmpeg-behind:{max(newer, key=lambda r: nums(r) + (0,) * (3 - len(nums(r))))}"]


# ---------------------------------------------------------------- LibreOffice

MONTHS = {m: i for i, m in enumerate(["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"], 1)}
HEAD_RE = re.compile(r"^(CVE-\d{4}-\d{4,7})\s+\S")
THIRD_PARTY_TITLE = "Third Party Advisories"
SECTION_TITLES = ("Highlighted Pre-release Discoveries", THIRD_PARTY_TITLE, "Document Liberation Project")
VERSION3_RE = re.compile(r"\b(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?:\.(\d{1,3}))?(?:\.(alpha|beta)\d*\+?)?")


def _lo_text(raw):
    text = raw.decode("utf-8", "replace") if isinstance(raw, bytes) else raw
    text = html.unescape(re.sub(r"<[^>]+>", "\n", text))
    text = re.sub(r"[ \t\xa0]+", " ", text)
    return [line.strip() for line in text.split("\n") if line.strip()]


def _date(s):
    m = re.match(r"^:?\s*([A-Za-z]{3})[a-z]*\.? (\d{1,2})(?:st|nd|rd|th)?,? (\d{4})\b", s.strip())
    if not m or m.group(1).lower() not in MONTHS:
        return None
    return f"{int(m.group(3)):04d}-{MONTHS[m.group(1).lower()]:02d}-{int(m.group(2)):02d}"


def _field(block, names):
    """Text after `<name>:` (same line or the next) for the first name found."""
    for i, line in enumerate(block):
        for n in names:
            if line.startswith(n):
                rest = line[len(n):].strip()
                rest = rest[1:].strip() if rest.startswith(":") else rest
                if not rest and i + 1 < len(block):
                    rest = block[i + 1].lstrip(":").strip()
                return rest
    return None


CLEAR_TEXTS = ("All versions of LibreOffice", "Not a Bug")   # explicit vendor dispositions
# Another product's fix (a bundled library): each item "<name> <version>".
OTHER_ITEM_RE = re.compile(r"^[A-Za-z][A-Za-z0-9+._-]*\s+v?\d{1,4}(?:\.\d{1,4}){1,3}$")


def line_sha(line):
    return hashlib.sha256(line.encode("utf-8")).hexdigest()


def libreoffice_page(raw):
    """→ {"advisories": {CVE: {...}}, "odd": [(line sha256, line, [CVE…])]} — heading blocks only."""
    text = raw.decode("utf-8", "replace") if isinstance(raw, bytes) else raw
    if not re.search(r"</html\s*>\s*$", text, re.I):
        # A cut-off page can drop advisories and so clear a pin (round-2 review 1).
        raise FeedError("LibreOffice advisories: incomplete page (no closing </html>)")
    lines = _lo_text(raw)
    heads = [i for i, l in enumerate(lines) if HEAD_RE.match(l) and i + 1 < len(lines) and lines[i + 1].startswith("Announced")]
    if not heads:
        raise FeedError("LibreOffice advisories: no advisory heading (CVE-… title + Announced) found")
    odd = [(line_sha(l), l, CVE_RE.findall(l)) for i, l in enumerate(lines) if HEAD_RE.match(l) and i not in heads]
    third = [i for i, l in enumerate(lines) if l == THIRD_PARTY_TITLE]
    stops = sorted(i for i, l in enumerate(lines) if l in SECTION_TITLES and l != THIRD_PARTY_TITLE)

    def third_party(i):
        """Inside the page's Third Party Advisories section (bundled libraries)."""
        start = max((s for s in third if s < i), default=None)
        return start is not None and not any(start < s < i for s in stops)

    # Every advisory entry of the page (a <details> element) must hold exactly
    # one heading block, or be a reviewed container (plan v7.11 §34.3): an
    # entry with no CVE heading (pre-release discoveries, third-party notes)
    # can never be skipped silently, whatever fields it has.
    text = raw.decode("utf-8", "replace") if isinstance(raw, bytes) else raw
    entries = re.findall(r"<details\b([^>]*)>(.*?)</details>", text, re.S | re.I)
    if len(re.findall(r"<details\b", text, re.I)) != len(entries) or len(re.findall(r"</details\s*>", text, re.I)) != len(entries):
        raise FeedError("LibreOffice advisories: unbalanced <details> entries")
    containers = []
    for attrs, body in entries:
        el = _lo_text(body)
        nheads = sum(1 for i, l in enumerate(el) if HEAD_RE.match(l) and i + 1 < len(el) and el[i + 1].startswith("Announced"))
        if nheads != 1:
            m = re.search(r'\bid="([^"]{1,80})"', attrs)
            containers.append((m.group(1) if m else "", hashlib.sha256("\n".join(el).encode("utf-8")).hexdigest(), el[0] if el else ""))
    out = {}
    for k, h in enumerate(heads):
        end = heads[k + 1] if k + 1 < len(heads) else len(lines)
        block = lines[h:end]
        for t_ in SECTION_TITLES:
            if t_ in block:
                block = block[:block.index(t_)]
        cve = HEAD_RE.match(lines[h]).group(1)
        announced = _date(_field(block, ("Announced",)) or "")
        fixtext = _field(block, ("Fixed in", "Addressed in"))
        fixed, product = [], None
        if fixtext is not None:
            if fixtext.strip() in CLEAR_TEXTS:
                product = "clear"
            elif "LibreOffice" in fixtext or not re.search(r"[A-Za-z]", re.sub(r"\b(and|or)\b", "", fixtext)):
                # The product is LibreOffice when named, or when the field is
                # bare version numbers ("6.2.5").
                product = "libreoffice"
                fixed = [tuple(int(m.group(x)) for x in (1, 2, 3)) for m in VERSION3_RE.finditer(fixtext) if not m.group(5)]
            elif all(OTHER_ITEM_RE.match(x.strip()) for x in re.split(r",|\band\b|\bor\b", fixtext) if x.strip()):
                product = "other"                 # e.g. "libvisio 0.1.11": a bundled library's version
            # else: unreadable ("Under investigation", a changed layout):
            # product stays None, the block is unparsed and no reviewed
            # disposition may clear it (round-1 review 4).
        at_least = [tuple(int(x) for x in m.groups())
                    for m in re.finditer(r"LibreOffice\s*>=\s*(\d{1,3})\.(\d{1,3})\.(\d{1,3})", "\n".join(block))]
        rec = {"announced": announced, "fixed": sorted(set(fixed)), "product": product, "atLeast": sorted(set(at_least)),
               "thirdParty": third_party(h) or product == "other",
               "parsed": announced is not None and (product in ("clear", "other") or bool(fixed))}
        prev = out.get(cve)
        if prev is not None and prev != rec:
            raise FeedError(f"LibreOffice advisories: {cve} has two different heading blocks")
        out[cve] = rec
    return {"advisories": out, "odd": odd, "containers": containers}


def libreoffice_blockers(pin, page, series):
    """→ (tokens, unknown CVE ids) for pin S.T.P[.B] (plan v7.11 §34.3 rules).
    `series`: the reviewed security/libreoffice-series.json document."""
    m = LO_PIN_RE.match(pin or "")
    if not m:
        raise FeedError(f"LibreOffice pin {pin!r} is not S.T.P[.B]")
    p = tuple(int(x) for x in m.groups())
    st = f"{p[0]}.{p[1]}"
    branch = ((series or {}).get("series") or {}).get(st, {}).get("branchWeekStart")
    dispositions = (series or {}).get("dispositions") or {}
    behind, unknown = [], set()
    for cve, a in sorted(page["advisories"].items()):
        if not a["parsed"]:
            unknown.add(cve)                                  # a required field did not parse: never cleared,
            continue                                          # not even by a disposition (the text changed)
        disp = dispositions.get(cve) or {}
        if st in disp.get("series", []) or pin in disp.get("versions", []):
            continue                                          # reviewed disposition with vendor evidence
        if a["product"] == "clear":
            continue                                          # "All versions of LibreOffice" / "Not a Bug"
        same = [v for v in a["fixed"] if v[:2] == p[:2]]
        if same:                                              # a fix on the pin's series
            above = [v for v in same if v > p]
            if above:
                behind.append(max(above))
            continue
        if a["atLeast"]:                                      # the vendor's "LibreOffice >= X"
            x = max(a["atLeast"])
            if p < x:
                behind.append(x)
            continue
        if a["product"] == "libreoffice" and not a["thirdParty"] and branch and a["announced"] < branch:
            continue                                          # a LibreOffice code fix on master before the series branched
        unknown.add(cve)
    reviewed = {n.get("lineSha256") for n in (series or {}).get("nonAdvisories", [])}
    for sha, line, ids in page["odd"]:
        if sha not in reviewed:
            unknown |= set(ids)
    reviewed_c = {(n.get("detailsId"), n.get("textSha256")) for n in (series or {}).get("containers", [])}
    for did, sha, title in page.get("containers", []):
        if (did, sha) not in reviewed_c:
            unknown.add(f"LO-ENTRY-{sha[:12]}")              # an entry without one CVE heading, not reviewed (or changed)
    tokens = [f"libreoffice-behind:{'.'.join(map(str, max(behind)))}"] if behind else []
    return tokens, sorted(unknown)


def load_series(text):
    try:
        d = json.loads(text)
    except ValueError as e:
        raise FeedError(f"security/libreoffice-series.json: not JSON: {e}")
    if not isinstance(d, dict) or d.get("schema") != 1 or not isinstance(d.get("series"), dict) \
            or not isinstance(d.get("nonAdvisories"), list):
        raise FeedError("security/libreoffice-series.json: expected {schema 1, series {}, nonAdvisories []}")
    for k, v in d["series"].items():
        if not re.match(r"^\d{1,3}\.\d{1,3}$", k) or not isinstance(v, dict) \
                or not re.match(r"^\d{4}-\d\d-\d\d$", str(v.get("branchWeekStart"))) or not v.get("evidence"):
            raise FeedError(f"security/libreoffice-series.json: series {k!r} needs branchWeekStart YYYY-MM-DD and evidence")
    for k, v in (d.get("dispositions") or {}).items():
        if not CVE_RE.fullmatch(k) or not isinstance(v, dict) or not v.get("evidence") or not v.get("reviewedAt") \
                or not (v.get("series") or v.get("versions")) \
                or not all(isinstance(s, str) and re.match(r"^\d{1,3}\.\d{1,3}$", s) for s in v.get("series", [])) \
                or not all(isinstance(s, str) and LO_PIN_RE.match(s) for s in v.get("versions", [])):
            raise FeedError(f"security/libreoffice-series.json: disposition {k!r} needs series [S.T] or versions, evidence and reviewedAt")
    for n in d.get("containers", []):
        if not isinstance(n, dict) or not re.match(r"^[0-9a-f]{64}$", str(n.get("textSha256"))) or not isinstance(n.get("detailsId"), str) \
                or not n.get("title") or not n.get("reason"):
            raise FeedError("security/libreoffice-series.json: each containers entry needs detailsId, textSha256, title and reason")
    for n in d["nonAdvisories"]:
        if not isinstance(n, dict) or not re.match(r"^[0-9a-f]{64}$", str(n.get("lineSha256"))) or not n.get("reason") \
                or not isinstance(n.get("ids"), list) or not all(isinstance(i, str) and CVE_RE.fullmatch(i) for i in n["ids"]):
            raise FeedError("security/libreoffice-series.json: each nonAdvisories entry needs the line's lineSha256, its ids and a reason")
    return d


# ---------------------------------------------------------------- one entry point

class Feeds:
    """Each upstream fetched at most once per run; `get` replaced in tests."""

    def __init__(self, get=fetch, series=None, urls=None):
        self.get, self._cache, self.series = get, {}, series
        self.urls = dict({"cft": CFT_URL, "ffmpeg": FFMPEG_URL, "tdf": TDF_URL}, **(urls or {}))

    def _once(self, key, fn):
        if key not in self._cache:
            try:
                self._cache[key] = ("ok", fn())
            except FeedError as e:
                self._cache[key] = ("failed", e)
        st, v = self._cache[key]
        if st == "failed":
            raise v
        return v

    def cft(self):
        return self._once("cft", lambda: cft_stable(self.get(self.urls["cft"])))

    def ffmpeg(self):
        def parse():
            master = []
            sec = ffmpeg_sections(self.get(self.urls["ffmpeg"]), master)
            self.ffmpeg_master = master
            return sec
        return self._once("ffmpeg", parse)

    def libreoffice(self):
        return self._once("lo", lambda: libreoffice_page(self.get(self.urls["tdf"])))

    def evaluate(self, component):
        """→ {"tokens": [...], "unknown": [CVE...], "evidence": str} for one
        inventory component whose watch is one of WATCHES."""
        w, v = component.get("watch"), component.get("version")
        if w == "chrome-for-testing":
            st = self.cft()
            return {"tokens": cft_blockers(v, st), "unknown": [],
                    "evidence": f"Chrome for Testing Stable {st['version']} (JSON timestamp {st['timestamp']}, sha256 {st['sha256']})"}
        if w == "ffmpeg-security":
            sec = self.ffmpeg()
            master = getattr(self, "ffmpeg_master", [])
            return {"tokens": ffmpeg_blockers(v, sec), "unknown": [],
                    "evidence": ffmpeg_evidence(sec, master)}
        if w == "libreoffice-tdf":
            if self.series is None:
                raise FeedError("LibreOffice: the reviewed security/libreoffice-series.json was not supplied")
            tokens, unknown = libreoffice_blockers(v, self.libreoffice(), self.series)
            return {"tokens": tokens, "unknown": unknown, "evidence": "TDF advisory page"}
        raise FeedError(f"{component.get('id')}: not a toolpack watch ({w!r})")


def describe(token):
    """Human line for a blocker token (pin issues, gate output)."""
    kind, _, ver = token.partition(":")
    return {
        "cft-stable": f"Chrome for Testing Stable is {ver}, not the pinned version",
        "ffmpeg-behind": f"FFmpeg published security release {ver} on the pinned line",
        "libreoffice-behind": f"The Document Foundation published security fix {ver} on the pinned series",
    }.get(kind, token)
