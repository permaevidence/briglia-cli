#!/usr/bin/env python3
"""LibreOffice must not fetch remote resources from documents (plan v7.11
§34.7 item 1). Real engine only (the Linux pack; on macOS only in the
fresh-Mac VM check): documents that reference a canary on loopback and on a
non-loopback own address are converted

  * by the CONTROL: the same LibreOffice with a fresh profile and no settings
    file (it must reach the canary, otherwise the case proves nothing and is
    recorded as not covered);
  * by PRODUCTION: `briglia __office-convert` (must convert and reach nothing).

Any production traffic fails the run (and so the release gate).

  office_canary_test.py <briglia> --store <XDG_DATA_HOME of a ready libreoffice pack> [--json OUT]
"""
import argparse
import glob
import http.server
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import zipfile

PNG = bytes.fromhex("89504e470d0a1a0a0000000d4948445200000001000000010806000000"
                    "1f15c4890000000d49444154789c6360000002000154a24f5d0000000049454e44ae426082")
HITS = {}
LOCK = threading.Lock()


class Canary(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with LOCK:
            HITS[self.path] = HITS.get(self.path, 0) + 1
        body = PNG if self.path.endswith(".png") else b"42"
        self.send_response(200)
        self.send_header("Content-Type", "image/png" if self.path.endswith(".png") else "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("briglia")
    ap.add_argument("--store", required=True, help="XDG_DATA_HOME with a ready libreoffice pack")
    ap.add_argument("--json")
    a = ap.parse_args()
    soffice = (glob.glob(os.path.join(a.store, "briglia-packs", "libreoffice", "*-g*", "**", "program", "soffice"), recursive=True) or [None])[0]
    if not soffice:
        print("✖ no LibreOffice pack in the store")
        return 1
    work = tempfile.mkdtemp(prefix="office-canary-")
    hosts = ["127.0.0.1"] + ([own_address()] if own_address() else [])
    servers = []
    rows, ok = [], True
    try:
        for host in hosts:
            srv = http.server.ThreadingHTTPServer((host, 0), Canary)
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            servers.append(srv)
            base = f"http://{host}:{srv.server_address[1]}"
            for who in ("control", "production"):
                docs = documents(work, base, who)
                for case, path in docs.items():
                    out = os.path.join(work, f"{who}-{case}-{host}")
                    os.makedirs(out, exist_ok=True)
                    if who == "control":
                        prof = tempfile.mkdtemp(prefix="ctl-profile-", dir=work)
                        p = subprocess.run([soffice, f"-env:UserInstallation=file://{prof}", "--headless", "--norestore",
                                            "--convert-to", "pdf", "--outdir", out, path], capture_output=True, text=True, timeout=300)
                    else:
                        env = dict(os.environ, XDG_DATA_HOME=a.store)
                        p = subprocess.run([a.briglia, "__office-convert", path, os.path.join(out, "out.pdf")],
                                           capture_output=True, text=True, timeout=600, env=env)
                    produced = bool(glob.glob(os.path.join(out, "*.pdf")))
                    key = [k for k in HITS if f"/{who}-{case}" in k]
                    rows.append({"host": host, "case": case, "who": who, "rc": p.returncode, "pdf": produced,
                                 "hits": sum(HITS[k] for k in key), "tail": (p.stdout + p.stderr)[-400:]})
        verdicts = []
        for host in hosts:
            for case in ("odt-linked-image", "odp-linked-image", "ods-webservice", "docx-external-image"):
                c = next(r for r in rows if r["host"] == host and r["case"] == case and r["who"] == "control")
                pr = next(r for r in rows if r["host"] == host and r["case"] == case and r["who"] == "production")
                if pr["hits"]:
                    v = "LEAK"
                elif not pr["pdf"] or pr["rc"] != 0:
                    v = "production conversion failed"
                elif c["hits"] == 0:
                    v = "not covered (the control stayed silent)"
                else:
                    v = "covered"
                bad = v in ("LEAK", "production conversion failed")
                ok &= not bad
                verdicts.append({"host": host, "case": case, "control": c["hits"], "production": pr["hits"], "verdict": v})
                print(f"{'✖' if bad else '✔'} {host} {case}: control {c['hits']} production {pr['hits']} → {v}")
        if a.json:
            with open(a.json, "w") as f:
                json.dump({"verdicts": verdicts, "rows": rows}, f, indent=1)
    finally:
        for s in servers:
            s.shutdown()
        shutil.rmtree(work, ignore_errors=True)
    print("✔ LibreOffice fetched nothing in production" if ok else "✖ LibreOffice canary FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
