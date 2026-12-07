#!/usr/bin/env python3
"""LibreOffice must not fetch remote resources from documents (plan v7.11
§34.7 item 1). Real engine only (the Linux pack; on macOS only in the
fresh-Mac VM check): documents that reference a canary on loopback and on a
non-loopback own address are converted

  * by the CONTROL: the same LibreOffice with a profile that turns every
    network-reaching setting on (no proxy, links always updated, recalculation
    on load) (it must reach the canary, otherwise the case proves nothing and is
    recorded as not covered);
  * by PRODUCTION: `briglia __office-convert` (must convert and reach nothing).

Any production traffic fails the run (and so the release gate).

  office_canary_test.py <briglia> --store <XDG_DATA_HOME of a ready libreoffice pack>
      [--python <the python pack's python3>] [--json OUT] [--loopback-only]

Every TCP connection to a canary counts, per destination, case and phase; a
row is covered only when both conversions succeeded and the control reached
the canary; a connection outside any conversion window fails the run.
"""
import argparse
import glob
import http.server
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import zipfile

PNG = bytes.fromhex("89504e470d0a1a0a0000000d4948445200000001000000010806000000"
                    "1f15c4890000000d49444154789c6360000002000154a24f5d0000000049454e44ae426082")
WINDOW = {"key": None}            # (host, who, case) while that conversion runs
HITS = {}                          # (host, who, case) -> connections, any method
STRAY = {}                         # host -> connections outside any window
LOCK = threading.Lock()


def canary_for(host):
    class Canary(http.server.BaseHTTPRequestHandler):
        def setup(self):
            super().setup()
            with LOCK:                 # every TCP connection counts, request or not
                k = WINDOW["key"]
                if k is not None and k[0] == host:
                    HITS[k] = HITS.get(k, 0) + 1
                else:
                    STRAY[host] = STRAY.get(host, 0) + 1

        def answer(self):
            body = PNG if self.path.endswith(".png") else b"42"
            self.send_response(200)
            self.send_header("Content-Type", "image/png" if self.path.endswith(".png") else "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        do_GET = do_HEAD = do_POST = do_PUT = do_OPTIONS = do_PROPFIND = answer

        def log_message(self, *a):
            pass
    return Canary


# The positive control's settings: everything that lets a document reach the
# network turned on, so a silent control means the document cannot, not that
# the defaults hid it (round-2 work: a fresh default profile stayed silent).
CONTROL_SETTINGS = [
    ("/org.openoffice.Inet/Settings", "ooInetProxyType", "0"),
    ("/org.openoffice.Office.Common/Security/Scripting", "BlockUntrustedRefererLinks", "false"),
    ("/org.openoffice.Office.Writer/Content/Update", "Link", "0"),        # always
    ("/org.openoffice.Office.Calc/Content/Update", "Link", "0"),          # always
    ("/org.openoffice.Office.Calc/Formula/Load", "OOXMLRecalcMode", "0"),  # always recalculate
    ("/org.openoffice.Office.Calc/Formula/Load", "ODFRecalcMode", "0"),
]


def control_profile(work):
    prof = tempfile.mkdtemp(prefix="ctl-profile-", dir=work)
    os.makedirs(os.path.join(prof, "user"))
    items = "".join(f'<item oor:path="{p}"><prop oor:name="{n}" oor:op="fuse"><value>{v}</value></prop></item>\n' for p, n, v in CONTROL_SETTINGS)
    with open(os.path.join(prof, "user", "registrymodifications.xcu"), "w") as f:
        f.write('<?xml version="1.0" encoding="UTF-8"?>\n<oor:items xmlns:oor="http://openoffice.org/2001/registry" '
                'xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">\n' + items + "</oor:items>\n")
    return prof


def own_address():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("192.0.2.1", 9))         # no packet is sent; picks the outgoing interface
        a = s.getsockname()[0]
    except OSError:
        a = None
    finally:
        s.close()
    return a if a and not a.startswith("127.") else None


def documents(d, base, tag):
    """{case: path} — each references base/<tag>-<case>(.png)."""
    out = {}
    img = lambda c: f"{base}/{tag}-{c}.png"       # noqa: E731
    out["odt-linked-image"] = os.path.join(d, f"{tag}-odt.fodt")
    with open(out["odt-linked-image"], "w") as f:
        f.write(f'''<?xml version="1.0" encoding="UTF-8"?>
<office:document xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0"
 xmlns:draw="urn:oasis:names:tc:opendocument:xmlns:drawing:1.0" xmlns:xlink="http://www.w3.org/1999/xlink"
 xmlns:svg="urn:oasis:names:tc:opendocument:xmlns:svg-compatible:1.0" office:version="1.3" office:mimetype="application/vnd.oasis.opendocument.text">
<office:body><office:text><text:p>linked image<draw:frame draw:name="i" svg:width="1cm" svg:height="1cm" text:anchor-type="as-char">
<draw:image xlink:href="{img('odt-linked-image')}" xlink:type="simple" xlink:show="embed" xlink:actuate="onLoad"/></draw:frame></text:p>
</office:text></office:body></office:document>''')
    out["odp-linked-image"] = os.path.join(d, f"{tag}-odp.fodp")
    with open(out["odp-linked-image"], "w") as f:
        f.write(f'''<?xml version="1.0" encoding="UTF-8"?>
<office:document xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:draw="urn:oasis:names:tc:opendocument:xmlns:drawing:1.0"
 xmlns:xlink="http://www.w3.org/1999/xlink" xmlns:svg="urn:oasis:names:tc:opendocument:xmlns:svg-compatible:1.0"
 xmlns:presentation="urn:oasis:names:tc:opendocument:xmlns:presentation:1.0" office:version="1.3" office:mimetype="application/vnd.oasis.opendocument.presentation">
<office:body><office:presentation><draw:page draw:name="p1"><draw:frame svg:x="1cm" svg:y="1cm" svg:width="5cm" svg:height="5cm">
<draw:image xlink:href="{img('odp-linked-image')}" xlink:type="simple" xlink:show="embed" xlink:actuate="onLoad"/></draw:frame></draw:page>
</office:presentation></office:body></office:document>''')
    out["ods-webservice"] = os.path.join(d, f"{tag}-ods.fods")
    with open(out["ods-webservice"], "w") as f:
        f.write(f'''<?xml version="1.0" encoding="UTF-8"?>
<office:document xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0"
 xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" office:version="1.3" office:mimetype="application/vnd.oasis.opendocument.spreadsheet">
<office:body><office:spreadsheet><table:table table:name="S"><table:table-row>
<table:table-cell table:formula="of:=WEBSERVICE(&quot;{base}/{tag}-ods-webservice&quot;)" office:value-type="string"><text:p>x</text:p></table:table-cell>
</table:table-row></table:table></office:spreadsheet></office:body></office:document>''')
    out["html-remote-image"] = os.path.join(d, f"{tag}-html.html")
    with open(out["html-remote-image"], "w") as f:
        f.write(f'<!doctype html><html><body><p>remote image</p><img src="{img("html-remote-image")}" width="20" height="20">'
                f'<link rel="stylesheet" href="{base}/{tag}-html-remote-image.css"></body></html>')
    out["docx-external-image"] = os.path.join(d, f"{tag}-docx.docx")
    with zipfile.ZipFile(out["docx-external-image"], "w") as z:
        z.writestr("[Content_Types].xml", '<?xml version="1.0"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
                   '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
                   '<Default Extension="xml" ContentType="application/xml"/>'
                   '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>')
        z.writestr("_rels/.rels", '<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                   '<Relationship Id="r1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>')
        z.writestr("word/_rels/document.xml.rels", '<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                   f'<Relationship Id="rImg" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="{img("docx-external-image")}" TargetMode="External"/></Relationships>')
        z.writestr("word/document.xml", '<?xml version="1.0"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" '
                   'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" '
                   'xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" '
                   'xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture">'
                   '<w:body><w:p><w:r><w:t>external image</w:t></w:r><w:r><w:drawing><wp:inline><wp:extent cx="914400" cy="914400"/><wp:docPr id="1" name="i"/>'
                   '<a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:pic><pic:nvPicPr><pic:cNvPr id="1" name="i"/><pic:cNvPicPr/></pic:nvPicPr>'
                   '<pic:blipFill><a:blip r:link="rImg"/></pic:blipFill><pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="914400" cy="914400"/></a:xfrm>'
                   '<a:prstGeom prst="rect"/></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p></w:body></w:document>')
    return out


OOXML_BUILD = r"""
import sys
from pptx import Presentation
from pptx.util import Inches
from openpyxl import Workbook
png, pptx_out, xlsx_out = sys.argv[1:4]
prs = Presentation()
s = prs.slides.add_slide(prs.slide_layouts[6])
s.shapes.add_picture(png, Inches(1), Inches(1), Inches(1), Inches(1))
prs.save(pptx_out)
wb = Workbook()
wb.active["A1"] = "=WEBSERVICE(\"@URL@\")"
wb.save(xlsx_out)
"""


def ooxml_documents(d, base, tag, python):
    """{case: path} for pptx (picture linked to the canary) and xlsx
    (WEBSERVICE to the canary), built with the pack's python-pptx/openpyxl."""
    if not python:
        return {}
    png = os.path.join(d, "one.png")
    with open(png, "wb") as f:
        f.write(PNG)
    raw_p, raw_x = os.path.join(d, f"{tag}-raw.pptx"), os.path.join(d, f"{tag}-raw.xlsx")
    script = OOXML_BUILD.replace("@URL@", f"{base}/{tag}-xlsx-webservice")
    r = subprocess.run([python, "-I", "-c", script, png, raw_p, raw_x], capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"✖ cannot build the PPTX/XLSX fixtures with {python}: {r.stderr[-400:]}")
    out = {}
    pptx = os.path.join(d, f"{tag}-pptx.pptx")
    with zipfile.ZipFile(raw_p) as zi, zipfile.ZipFile(pptx, "w", zipfile.ZIP_DEFLATED) as zo:
        for it in zi.infolist():
            data = zi.read(it.filename)
            if it.filename == "ppt/slides/_rels/slide1.xml.rels":
                data = re.sub(rb'Target="\.\./media/image1\.png"', f'Target="{base}/{tag}-pptx-linked-image.png" TargetMode="External"'.encode(), data)
            elif it.filename == "ppt/slides/slide1.xml":
                data = data.replace(b"r:embed=", b"r:link=")
            zo.writestr(it, data)
    out["pptx-linked-image"] = pptx
    xlsx = os.path.join(d, f"{tag}-xlsx.xlsx")
    shutil.copy(raw_x, xlsx)
    out["xlsx-webservice"] = xlsx
    return out


ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def selected_member(briglia, store, pack, command):
    """The member behind `command` in the generation production selects for
    `pack` (asked of `briglia toolchain status --json`, the product's own
    selector), or (None, why). A retired or repaired generation left on disk
    is never used (round-3 review 3)."""
    r = subprocess.run([briglia, "toolchain", "status", "--json"], capture_output=True, text=True, timeout=120,
                       env=dict(os.environ, XDG_DATA_HOME=store))
    try:
        st = next(p for p in json.loads(r.stdout)["packs"] if p["id"] == pack)
    except (ValueError, KeyError, StopIteration):
        return None, f"briglia toolchain status --json gave no {pack} entry (exit {r.returncode})"
    if st.get("state") != "ready" or not isinstance(st.get("generation"), int):
        return None, f"the {pack} pack is not ready ({st.get('state')})"
    if st.get("via_previous"):
        return None, f"the {pack} pack runs a previous pin; the canary measures the current pin only"
    pin = next(x for x in json.load(open(os.path.join(ROOT, "packs", "packs.json")))["packs"] if x["id"] == pack)
    gens = [d for d in glob.glob(os.path.join(store, "briglia-packs", pack, f"{st['version']}-*-g{st['generation']}")) if os.path.isdir(d)]
    if len(gens) != 1:
        return None, f"{len(gens)} folders match the selected {pack} generation g{st['generation']}"
    members = {c["name"]: c["member"] for pp in pin["platforms"].values() for c in pp.get("commands", [])}
    path = os.path.join(gens[0], members[command])
    if not (os.path.isfile(path) and os.access(path, os.X_OK)):
        return None, f"{path} is not an executable member"
    return path, None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("briglia")
    ap.add_argument("--store", required=True, help="XDG_DATA_HOME with a ready libreoffice pack")
    ap.add_argument("--python", help="the python pack's interpreter (builds the PPTX/XLSX cases; default: the pack in --store)")
    ap.add_argument("--json")
    ap.add_argument("--loopback-only", action="store_true", help="accept a machine without a non-loopback address")
    a = ap.parse_args()
    # The control runs exactly the LibreOffice production selects.
    soffice, why = selected_member(a.briglia, a.store, "libreoffice", "soffice")
    if not soffice:
        print(f"✖ no usable LibreOffice for the control: {why}")
        return 1
    if not a.python:
        # The PPTX/XLSX cases need python-pptx/openpyxl: the python pack in the
        # same store; without it the run would silently skip two formats.
        a.python, why = selected_member(a.briglia, a.store, "python", "briglia-python")
        if not a.python:
            print(f"✖ no python pack for the PPTX/XLSX cases ({why}); install it or pass --python")
            return 1
    other = own_address()
    if other is None and not a.loopback_only:
        print("✖ no non-loopback address found: the canary would test loopback alone (pass --loopback-only to accept that)")
        return 1
    hosts = ["127.0.0.1"] + ([other] if other else [])
    work = tempfile.mkdtemp(prefix="office-canary-")
    servers, rows, ok = [], [], True
    cases = ["odt-linked-image", "odp-linked-image", "ods-webservice", "html-remote-image", "docx-external-image",
             "pptx-linked-image", "xlsx-webservice"]
    try:
        for host in hosts:
            srv = http.server.ThreadingHTTPServer((host, 0), canary_for(host))
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            servers.append(srv)
            base = f"http://{host}:{srv.server_address[1]}"
            for who in ("control", "production"):
                docs = dict(documents(work, base, who), **ooxml_documents(work, base, who, a.python))
                for case, path in docs.items():
                    out = os.path.join(work, f"{who}-{case}-{len(servers)}")
                    os.makedirs(out, exist_ok=True)
                    key = (host, who, case)
                    with LOCK:
                        WINDOW["key"] = key
                    try:
                        if who == "control":
                            prof = control_profile(work)
                            p = subprocess.run([soffice, f"-env:UserInstallation=file://{prof}", "--headless", "--norestore",
                                                "--convert-to", "pdf", "--outdir", out, path], capture_output=True, text=True, timeout=300)
                        else:
                            env = dict(os.environ, XDG_DATA_HOME=a.store)
                            p = subprocess.run([a.briglia, "__office-convert", path, os.path.join(out, "out.pdf")],
                                               capture_output=True, text=True, timeout=600, env=env)
                        time.sleep(1.0)                    # late connections still land in this window
                    finally:
                        with LOCK:
                            WINDOW["key"] = None
                    rows.append({"destination": "loopback" if host == "127.0.0.1" else "non-loopback", "case": case, "who": who,
                                 "rc": p.returncode, "pdf": bool(glob.glob(os.path.join(out, "*.pdf"))), "hits": HITS.get(key, 0),
                                 "tail": (p.stdout + p.stderr)[-400:]})
        verdicts = []
        for dest in sorted({r["destination"] for r in rows}):
            for case in cases:
                c = next(r for r in rows if r["destination"] == dest and r["case"] == case and r["who"] == "control")
                pr = next(r for r in rows if r["destination"] == dest and r["case"] == case and r["who"] == "production")
                if pr["hits"]:
                    v = "LEAK"
                elif not pr["pdf"] or pr["rc"] != 0:
                    v = "production conversion failed"
                elif not c["pdf"] or c["rc"] != 0:
                    v = "not covered (the control conversion failed)"
                elif c["hits"] == 0:
                    v = "not covered (the control stayed silent)"
                else:
                    v = "covered"
                bad = v in ("LEAK", "production conversion failed")
                ok &= not bad
                verdicts.append({"destination": dest, "case": case, "control": c["hits"], "production": pr["hits"], "verdict": v})
                print(f"{'✖' if bad else '✔'} {dest} {case}: control {c['hits']} production {pr['hits']} → {v}")
        stray = sum(STRAY.values())
        if stray:
            ok = False
            print(f"✖ {stray} connection(s) reached a canary outside any conversion window")
        covered = sum(v["verdict"] == "covered" for v in verdicts)
        print(f"  {covered}/{len(verdicts)} rows covered by a positive control")
        for dest in sorted({v["destination"] for v in verdicts}):
            if not any(v["verdict"] == "covered" for v in verdicts if v["destination"] == dest):
                ok = False             # a canary that never fired proves nothing
                print(f"✖ {dest}: no case reached the canary even in the control; the run proves nothing")
        if a.json:
            with open(a.json, "w") as f:
                # Destinations as classes only: the JSON may be uploaded from CI.
                json.dump({"verdicts": verdicts, "rows": rows, "stray": stray, "covered": covered}, f, indent=1)
    finally:
        for s in servers:
            s.shutdown()
        shutil.rmtree(work, ignore_errors=True)
    print("✔ LibreOffice fetched nothing in production" if ok else "✖ LibreOffice canary FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
