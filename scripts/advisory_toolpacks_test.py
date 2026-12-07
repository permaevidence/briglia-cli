#!/usr/bin/env python3
"""Offline checks of scripts/advisory_toolpacks.py (plan v7.11 §34.3) on the
frozen captures in scripts/fixtures/toolpack-feeds/ (2026-12-06), plus
deliberate breaks (planted bugs P600–P6xx) that each must be caught.

  advisory_toolpacks_test.py [--no-breaks]
"""
import copy
import gzip
import importlib.util
import json
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SCRIPT = os.path.join(HERE, "advisory_toolpacks.py")
FX = os.path.join(HERE, "fixtures", "toolpack-feeds")
SERIES = os.path.join(ROOT, "security", "libreoffice-series.json")


def load(path):
    sys.path.insert(0, HERE)
    spec = importlib.util.spec_from_file_location("advisory_toolpacks_under_test", path)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


def raw(name):
    p = os.path.join(FX, name)
    if name.endswith(".gz"):
        with gzip.open(p, "rb") as f:
            return f.read()
    with open(p, "rb") as f:
        return f.read()


CFT = raw("cft-2026-12-06.json")
FF = raw("ffmpeg-security-2026-12-06.html.gz").decode("utf-8")
TDF = raw("tdf-advisories-2026-12-06.html.gz").decode("utf-8")


def checks(path):
    t = load(path)
    out = []

    def check(label, ok, detail=""):
        out.append((label, bool(ok), detail))

    def fails(fn, *a):
        try:
            fn(*a)
            return False
        except t.FeedError:
            return True

    # Chrome for Testing
    st = t.cft_stable(CFT)
    check("CfT: Stable parsed with timestamp and SHA-256", st["version"] == "158.0.8127.107" and st["timestamp"] and len(st["sha256"]) == 64)
    check("CfT: the pin equal to Stable is clear", t.cft_blockers("158.0.8127.107", st) == [])
    check("CfT: an older pin is blocked with the observed Stable", t.cft_blockers("158.0.8127.100", st) == ["cft-stable:158.0.8127.107"])
    check("CfT: a newer pin (Beta) is blocked too (exact equality only)", t.cft_blockers("160.0.8195.7", st) == ["cft-stable:158.0.8127.107"])
    bad = json.loads(CFT)
    bad["channels"]["Stable"]["version"] = "158.0"
    check("CfT: a malformed Stable version fails the feed", fails(t.cft_stable, json.dumps(bad).encode()))
    bad = json.loads(CFT)
    del bad["timestamp"]
    check("CfT: a missing timestamp fails the feed", fails(t.cft_stable, json.dumps(bad).encode()))
    check("CfT: not JSON fails the feed", fails(t.cft_stable, b"<html>"))

    # ffmpeg
    s = t.ffmpeg_sections(FF.encode())
    check("ffmpeg: the page parses into release lines", len(s) >= 5 and "8.1" in s and "9.0" in s)
    check("ffmpeg: the pin 9.1 (no section on a complete page) is clear", t.ffmpeg_blockers("9.1", s) == [])
    check("ffmpeg: a pin behind a security release of its line is blocked", t.ffmpeg_blockers("8.1", s) == ["ffmpeg-behind:8.1.2"]
          and t.ffmpeg_blockers("8.1.1", s) == ["ffmpeg-behind:8.1.2"] and t.ffmpeg_blockers("8.1.2", s) == [])
    check("ffmpeg: the pinned line's heading in an unknown layout fails the feed (five valid sections remain)",
          fails(t.ffmpeg_sections, FF.replace("<h2>FFmpeg 9.0</h2>", "<h2>FFmpeg&nbsp;9.0 (current)</h2>").encode()))
    check("ffmpeg: a release heading that is not of its line fails the feed",
          fails(t.ffmpeg_sections, FF.replace("<h3>8.1.2</h3>", "<h3>8.2.1</h3>", 1).encode()))
    i = FF.index("<h3>8.1.2</h3>")
    j = FF.index("</pre>", i)
    check("ffmpeg: a release section without any CVE fails the feed",
          fails(t.ffmpeg_sections, (FF[:i] + "<h3>8.1.2</h3><p>none</p>" + FF[j + 6:]).encode()))
    check("ffmpeg: a truncated page (fewer than five lines) fails the feed", fails(t.ffmpeg_sections, FF[:FF.index("<h2>FFmpeg 7.1</h2>")].encode()))
    check("ffmpeg: a pin that is not N.M[.P] fails", fails(t.ffmpeg_blockers, "9.1-static", s))
    attr = t.ffmpeg_sections(FF.replace("<h3>8.1.2</h3>", '<h3 id="release-8.1.2">8.1.2</h3>', 1)
                             .replace("<h2>FFmpeg 8.1</h2>", '<h2 class="line">FFmpeg <a name="81">8.1</a></h2>', 1).encode())
    check("ffmpeg: headings with attributes or inner tags parse the same (round-1 review 3)",
          attr == s and t.ffmpeg_blockers("8.1.1", attr) == ["ffmpeg-behind:8.1.2"])
    cut = FF[:FF.index("<h2>FFmpeg 6.0</h2>")]
    check("ffmpeg: a response cut off before </html> fails the feed", fails(t.ffmpeg_sections, cut.encode()))
    closed = t.ffmpeg_sections((cut + "</body></html>").encode())
    check("ffmpeg: a pinned line older than every line listed is not cleared by its absence",
          "6.0" not in closed and fails(t.ffmpeg_blockers, "6.0", closed) and t.ffmpeg_blockers("6.0", s) != [])
    master = []
    t.ffmpeg_sections(FF.encode(), master)
    ev = t.ffmpeg_evidence(s, master)
    check("ffmpeg: the evidence counts git-master fixes in no numbered release (the frozen capture has none)",
          f"{len(set(master))} CVE(s) listed under git master, 0 of them in no numbered release" in ev
          and "1 of them" in t.ffmpeg_evidence(s, master + ["CVE-2099-0001"]), ev)
    check("ffmpeg: the git-master fixes are collected for the report", len(master) > 0 and all(x.startswith("CVE-") for x in master), master[:3])

    # LibreOffice
    with open(SERIES, encoding="utf-8") as f:
        series = t.load_series(f.read())
    page = t.libreoffice_page(TDF.encode())
    check("TDF: 127 heading blocks and the two reviewed entries", len(page["advisories"]) == 127 and len(page["containers"]) == 2)
    check("TDF: CVE-2018-10583 ('Addressed in', two versions) parses",
          page["advisories"]["CVE-2018-10583"]["fixed"] == [(5, 4, 7), (6, 0, 4)] and page["advisories"]["CVE-2018-10583"]["parsed"])
    check("TDF: 'All versions of LibreOffice' and 'Not a Bug' are explicit dispositions",
          page["advisories"]["CVE-2017-7856"]["product"] == "clear" and page["advisories"]["CVE-2018-14939"]["product"] == "clear")
    check("TDF: the libvisio advisory names another product", page["advisories"]["CVE-2026-106535"]["product"] == "other")
    check("TDF: the OpenSSL and Python sets are third-party blocks",
          page["advisories"]["CVE-2014-0160"]["thirdParty"] and page["advisories"]["CVE-2013-1752"]["thirdParty"]
          and not page["advisories"]["CVE-2026-63272"]["thirdParty"])
    check("TDF: the pin 26.8.3.1 is clear with the reviewed facts", t.libreoffice_blockers("26.8.3.1", page, series) == ([], []))
    bare = dict(series, dispositions={}, containers=[])
    want = ["CVE-2013-1752", "CVE-2014-0160", "CVE-2022-30190", "CVE-2026-106535"]
    toks, unk = t.libreoffice_blockers("26.8.3.1", page, bare)
    check("TDF: without dispositions or container reviews: four CVEs and the two entries are unknown blockers",
          toks == [] and [u for u in unk if u.startswith("CVE-")] == want and sum(u.startswith("LO-ENTRY-") for u in unk) == 2, unk)
    check("TDF: an older pin on the series is behind the newest fix", t.libreoffice_blockers("26.8.1.1", page, series)[0] == ["libreoffice-behind:26.8.3"])
    check("TDF: a pin of an older series is behind on its own series", t.libreoffice_blockers("26.2.0.3", page, series)[0] == ["libreoffice-behind:26.8.3"])
    toks, unk = t.libreoffice_blockers("26.8.4.1", page, series)
    check("TDF: a next version keeps the version-scoped dispositions out (libvisio, OpenSSL, Python re-reviewed)",
          unk == ["CVE-2013-1752", "CVE-2014-0160", "CVE-2026-106535"], unk)
    nxt = dict(series, series=dict(series["series"], **{"27.2": {"branchWeekStart": "2026-12-01", "evidence": "x"}}))
    check("TDF: the next series branched after the libvisio advisory still blocks it (no date rule for another product)",
          "CVE-2026-106535" in t.libreoffice_blockers("27.2.0.1", page, nxt)[1])
    assert TDF.count("<p><strong>Fixed in</strong>: libvisio 0.1.11</p>") == 1
    broken = TDF.replace("<p><strong>Fixed in</strong>: libvisio 0.1.11</p>", "<p><strong>Resolution</strong>: libvisio 0.1.11</p>")
    pb = t.libreoffice_page(broken.encode())
    check("TDF: a changed fix field on a CVE with a disposition is unknown (parse before disposition)",
          "CVE-2026-106535" in t.libreoffice_blockers("26.8.3.1", pb, series)[1], pb["advisories"]["CVE-2026-106535"])
    for text in ("Under investigation", "the next libvisio release", "libvisio"):
        pv = t.libreoffice_page(TDF.replace("<p><strong>Fixed in</strong>: libvisio 0.1.11</p>", f"<p><strong>Fixed in</strong>: {text}</p>").encode())
        check(f"TDF: an unreadable fix value ({text!r}) under a known label is unparsed and keeps its CVE (round-1 review 4)",
              not pv["advisories"]["CVE-2026-106535"]["parsed"] and "CVE-2026-106535" in t.libreoffice_blockers("26.8.3.1", pv, series)[1],
              pv["advisories"]["CVE-2026-106535"])
    cut = TDF[:TDF.index("</details>") + len("</details>")]
    check("TDF: a page cut off after the first </details> fails the feed (round-2 review 1)", fails(t.libreoffice_page, cut.encode()))
    check("fetch: a body shorter than its Content-Length is a cut-off answer",
          fails(t.check_length, "u", "162041", None, cut.encode()) and fails(t.check_length, "u", "x", None, b"a")
          and t.check_length("u", str(len(TDF.encode())), None, TDF.encode()) is None
          and t.check_length("u", "5", "gzip", b"longer than five") is None and t.check_length("u", None, None, b"z") is None)
    import http.server
    import threading

    class Cut(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_GET(self):
            self.send_response(200)
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(b"5\r\nhello\r\n3e8\r\npartial")
            self.wfile.flush()
            self.close_connection = True

        def log_message(self, *a):
            pass
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Cut)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    try:
        cut_err = fails(t.fetch, f"http://127.0.0.1:{srv.server_address[1]}/x", t.MAX_PAGE, 10, 0)
    finally:
        srv.shutdown()
    check("fetch: a chunked answer cut off mid-transfer is a FeedError, never an escaping IncompleteRead (round-3 review 1)", cut_err)
    mut = TDF.replace("Stack-buffer-overflow in locale key construction", "Stack overflow in locale keys")
    mut = mut.replace("LibreOffice 26.8.0.0.alpha0+</p>", "</p>")
    unk = t.libreoffice_blockers("26.8.3.1", t.libreoffice_page(mut.encode()), series)[1]
    check("TDF: a renamed reviewed entry without its fix field blocks again", any(u.startswith("LO-ENTRY-") for u in unk), unk)
    m2 = TDF.replace("CVE-2018-14939 was assigned", "CVE-2018-14939 has been assigned", 1)
    check("TDF: a changed non-advisory line blocks its IDs", "CVE-2018-14939" in t.libreoffice_blockers("26.8.3.1", t.libreoffice_page(m2.encode()), series)[1])
    check("TDF: a page without headings fails the feed", fails(t.libreoffice_page, b"<html><p>CVE-2026-1 x</p></html>"))
    check("TDF: unbalanced entries fail the feed (an extra opening or closing tag)",
          fails(t.libreoffice_page, (TDF + "<details id=\"x\">").encode()) and fails(t.libreoffice_page, (TDF + "</details>").encode()))
    s2 = copy.deepcopy(series)
    s2["dispositions"]["CVE-2026-106535"].pop("evidence")
    check("series file: a disposition without evidence is refused", fails(t.load_series, json.dumps(s2)))
    check("tokens: only the three prefixes with versions", t.valid_token("cft-stable:158.0.8127.107") and t.valid_token("ffmpeg-behind:8.1.2")
          and t.valid_token("libreoffice-behind:26.8.3") and not t.valid_token("cft-stable:latest") and not t.valid_token("node-behind:v1.2.3"))

    # one entry point
    gets = {t.CFT_URL: CFT, t.FFMPEG_URL: FF.encode(), t.TDF_URL: TDF.encode()}
    calls = []

    def get(url, *a, **k):
        calls.append(url)
        return gets[url]
    feeds = t.Feeds(get=get, series=series)
    r1 = feeds.evaluate({"id": "toolpack:chrome-headless-shell", "watch": "chrome-for-testing", "version": "158.0.8127.107"})
    r2 = feeds.evaluate({"id": "toolpack:chromium", "watch": "chrome-for-testing", "version": "158.0.8127.107"})
    r3 = feeds.evaluate({"id": "toolpack:libreoffice", "watch": "libreoffice-tdf", "version": "26.8.3.1"})
    check("Feeds: each upstream fetched once per run; evidence carries the CfT timestamp and SHA-256",
          calls.count(t.CFT_URL) == 1 and r1["tokens"] == r2["tokens"] == [] and "sha256" in r1["evidence"] and r3 == {"tokens": [], "unknown": [], "evidence": "TDF advisory page"})

    def broken_get(url, *a, **k):
        raise t.FeedError("offline")
    check("Feeds: a failed fetch is a feed failure, never clear",
          fails(t.Feeds(get=broken_get, series=series).evaluate, {"id": "x", "watch": "ffmpeg-security", "version": "9.1"}))
    check("Feeds: LibreOffice without the reviewed series file fails",
          fails(t.Feeds(get=get).evaluate, {"id": "x", "watch": "libreoffice-tdf", "version": "26.8.3.1"}))
    return out


BREAKS = [
    ("P600 CfT newer pins accepted", 'return [] if pin == stable["version"] else', 'return [] if pin >= stable["version"] else'),
    ("P601 ffmpeg unknown headings skipped", '            raise FeedError(f"ffmpeg security page: unrecognised section heading {head[:60]!r}")', "            continue"),
    ("P602 ffmpeg empty release sections accepted", '                raise FeedError(f"ffmpeg security page: release {rel} lists no CVE")', "                pass"),
    ("P603 ffmpeg line test off", "    newer = [rel for rel in sections.get(line, {}) if nums", "    newer = [rel for rel in sections.get(line + 'x', {}) if nums"),
    ("P604 LibreOffice disposition before parse", '''        if not a["parsed"]:
            unknown.add(cve)''', '''        if not a["parsed"] and cve not in dispositions:
            unknown.add(cve)'''),
    ("P605 LibreOffice date rule for third-party blocks", 'if a["product"] == "libreoffice" and not a["thirdParty"] and branch', 'if a["product"] in ("libreoffice", "other") and branch'),
    ("P606 LibreOffice unreviewed entries ignored", '            unknown.add(f"LO-ENTRY-{sha[:12]}")', "            pass"),
    ("P607 LibreOffice non-advisory lines by ID", "        if sha not in reviewed:", "        if False:"),
    ("P608 LibreOffice >= X ignored", '''        if a["atLeast"]:''', '''        if False:'''),
    ("P609 LibreOffice behind on series ignored", '''            if above:
                behind.append(max(above))''', '''            if False:
                behind.append(max(above))'''),
    ("P636 ffmpeg release headings with attributes skipped", 'H3_RE = re.compile(r"<h3\\b[^>]*>(.*?)</h3\\s*>", re.I | re.S)',
     'H3_RE = re.compile(r"<h3>(.*?)</h3\\s*>", re.I | re.S)'),
    ("P637 ffmpeg cut-off answer accepted", '        raise FeedError("ffmpeg security page: incomplete (no closing </html>)")', "        pass"),
    ("P638 ffmpeg absent old line cleared", '        raise FeedError(f"ffmpeg security page: the pinned line {line} is older than every line listed")', "        pass"),
    ("P639 LibreOffice any other text counts as another product", '            elif all(OTHER_ITEM_RE.match(x.strip()) for x in re.split(r",|\\band\\b|\\bor\\b", fixtext) if x.strip()):',
     "            elif True:"),
    ("P644 a short read against Content-Length accepted", "    if n != len(raw):", "    if False:"),
    ("P645 a cut-off TDF page parsed", '        raise FeedError("LibreOffice advisories: incomplete page (no closing </html>)")', "        pass"),
    ("P647 an interrupted HTTP read escapes fetch", "        except (urllib.error.URLError, OSError, http.client.HTTPException) as e:",
     "        except (urllib.error.URLError, OSError) as e:"),
    ("P610 Feeds failure cached as clear", '''        if st == "failed":
            raise v''', '''        if st == "failed":
            return {}'''),
]


def main():
    res = checks(SCRIPT)
    bad = [r for r in res if not r[1]]
    for label, ok, detail in res:
        print(f"{'✔' if ok else '✖'} {label}" + ("" if ok else f" — {str(detail)[:300]}"))
    if bad:
        print(f"\n{len(bad)} of {len(res)} toolpack feed checks FAILED")
        return 1
    print(f"\nall {len(res)} toolpack feed checks passed")
    if "--no-breaks" in sys.argv:
        return 0
    src = open(SCRIPT, encoding="utf-8").read()
    tmp = tempfile.mkdtemp(prefix="toolpacks-breaks-")
    caught = 0
    for label, old, new in BREAKS:
        if src.count(old) != 1:
            print(f"✖ break {label!r}: anchor not found exactly once")
            return 1
        # A fresh folder per mutant: two mutants of the same size written in
        # the same second would otherwise reuse the first one's cached bytecode.
        path = os.path.join(tempfile.mkdtemp(dir=tmp), "advisory_toolpacks.py")
        with open(path, "w", encoding="utf-8") as f:
            f.write(src.replace(old, new))
        try:
            failed = [r[0] for r in checks(path) if not r[1]]
        except Exception as e:     # a crash of the mutant also counts as caught
            failed = [f"crash: {type(e).__name__}"]
        print(f"{'✔' if failed else '✖'} break caught: {label}" + (f" ({failed[0]})" if failed else " — NOT caught"))
        caught += bool(failed)
    print(f"\n{caught}/{len(BREAKS)} deliberate breaks caught")
    return 0 if caught == len(BREAKS) else 1


if __name__ == "__main__":
    sys.exit(main())
