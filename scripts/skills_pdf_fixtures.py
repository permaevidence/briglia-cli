#!/usr/bin/env python3
"""Hand-written PDF fixtures with known answers (toolchain plan §8.1, §33.8).

Standard library only: every object is written by hand (no third-party
writer), so the fixtures stay valid across every future pin. Shared by
scripts/skills_known_truth.py and scripts/skills_scripts_test.py.

Each fixture is (file name, bytes, truth dict). Truth keys:
  pages, mediabox (page 1), size_150 (pixel size of page 1 at 150 dpi as
  pdftoppm computes it), boxes [(x, y, w, h, rgb)] in PDF points of page 1,
  page_size (pdfinfo's string), pdf_version, text (sentinels of page 1),
  opens (False = must be refused with one error line), form_pixels.
"""
import hashlib
import struct

PAD = bytes.fromhex("28BF4E5E4E758A4164004E56FFFA01082E2E00B6D0683E802F0CA9FE6453697A")


def rc4(key, data):
    s = list(range(256))
    j = 0
    for i in range(256):
        j = (j + s[i] + key[i % len(key)]) % 256
        s[i], s[j] = s[j], s[i]
    out = bytearray()
    i = j = 0
    for byte in data:
        i = (i + 1) % 256
        j = (j + s[i]) % 256
        s[i], s[j] = s[j], s[i]
        out.append(byte ^ s[(s[i] + s[j]) % 256])
    return bytes(out)


class Encryption:
    """Standard security handler, revision 2 (40-bit RC4)."""

    def __init__(self, user=b"", owner=b"owner-7731", file_id=b"briglia-known-truth-0001"[:16]):
        self.id = file_id
        self.p = -44  # print allowed, the rest as a typical owner-password file
        upad = (user + PAD)[:32]
        okey = hashlib.md5((owner + PAD)[:32]).digest()[:5]
        self.o = rc4(okey, upad)
        h = hashlib.md5(upad + self.o + struct.pack("<i", self.p) + self.id).digest()
        self.key = h[:5]
        self.u = rc4(self.key, PAD)

    def obj_key(self, num, gen=0):
        k = self.key + struct.pack("<I", num)[:3] + struct.pack("<H", gen)[:2]
        return hashlib.md5(k).digest()[:min(16, len(self.key) + 5)]

    def dict(self):
        return (b"<< /Filter /Standard /V 1 /R 2 /O <" + self.o.hex().encode() + b"> /U <" + self.u.hex().encode()
                + b"> /P " + str(self.p).encode() + b" >>")


def build(objs, header=b"1.7", enc=None, broken_xref=False, truncate=None):
    """objs: object bodies 1..n; body None = skipped. Object 1 is the catalog.
    A body may be a (dict_bytes, stream_bytes) pair for a stream."""
    b = bytearray(b"%PDF-" + header + b"\n%\xe2\xe3\xcf\xd3\n")
    offs = []
    n = len(objs)
    enc_num = None
    if enc is not None:
        objs = list(objs) + [None]
        enc_num = len(objs)
        n = enc_num
    for i, body in enumerate(objs, 1):
        offs.append(len(b))
        if i == enc_num:
            data = enc.dict()
        elif isinstance(body, tuple):
            d, s = body
            if enc is not None:
                s = rc4(enc.obj_key(i), s)
            data = d.replace(b"%LEN%", str(len(s)).encode()) + b"\nstream\n" + s + b"\nendstream"
        else:
            data = body
            if enc is not None and b"(" in data:
                # Encrypt literal strings of this object (simple fixtures: no nesting/escapes).
                out, k, pos = bytearray(), enc.obj_key(i), 0
                while True:
                    a = data.find(b"(", pos)
                    if a < 0:
                        out += data[pos:]
                        break
                    z = data.find(b")", a)
                    out += data[pos:a] + b"<" + rc4(k, data[a + 1:z]).hex().encode() + b">"
                    pos = z + 1
                data = bytes(out)
        b += f"{i} 0 obj\n".encode() + data + b"\nendobj\n"
    x = len(b)
    b += f"xref\n0 {n + 1}\n0000000000 65535 f \n".encode()
    for o in offs:
        b += f"{(o + 7) if broken_xref else o:010d} 00000 n \n".encode()
    trailer = f"trailer\n<< /Size {n + 1} /Root 1 0 R".encode()
    if enc is not None:
        trailer += f" /Encrypt {enc_num} 0 R /ID [<{enc.id.hex()}> <{enc.id.hex()}>]".encode()
    b += trailer + f" >>\nstartxref\n{x}\n%%EOF\n".encode()
    data = bytes(b)
    return data[:truncate] if truncate else data


def stream(content, extra=b""):
    return (b"<< /Length %LEN% " + extra + b">>", content)


FONT = b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"


def icc_linear_srgb():
    """A valid ICC v2 RGB display profile: sRGB primaries (D50-adapted) with a
    LINEAR tone curve (gamma 1.0). A renderer that applies it shows a 0.5 grey
    as sRGB ≈ 188; one that ignores it (DeviceRGB fallback) shows 128."""
    def s15(v):
        return struct.pack(">i", int(round(v * 65536)))

    def xyz(x, y, z):
        return b"XYZ " + b"\0" * 4 + s15(x) + s15(y) + s15(z)

    curv = b"curv" + b"\0" * 4 + struct.pack(">I", 1) + struct.pack(">H", 0x0100) + b"\0\0"
    text = b"Briglia linear sRGB"
    desc = (b"desc" + b"\0" * 4 + struct.pack(">I", len(text) + 1) + text + b"\0" + struct.pack(">II", 0, 0)
            + struct.pack(">HB", 0, 0) + b"\0" * 67)
    cprt = b"text" + b"\0" * 4 + b"public domain\0"
    tags = [(b"desc", desc), (b"wtpt", xyz(0.9642, 1.0, 0.8249)), (b"rXYZ", xyz(0.4361, 0.2225, 0.0139)),
            (b"gXYZ", xyz(0.3851, 0.7169, 0.0971)), (b"bXYZ", xyz(0.1431, 0.0606, 0.7141)),
            (b"rTRC", curv), (b"gTRC", curv), (b"bTRC", curv), (b"cprt", cprt)]
    table_len = 4 + 12 * len(tags)
    offset = 128 + table_len
    body, table = b"", struct.pack(">I", len(tags))
    for sig, data in tags:
        while (offset + len(body)) % 4:
            body += b"\0"
        table += sig + struct.pack(">II", offset + len(body), len(data))
        body += data
    size = 128 + len(table) + len(body)
    header = (struct.pack(">I", size) + b"\0" * 4 + struct.pack(">I", 0x02100000) + b"mntrRGB XYZ "
              + struct.pack(">6H", 2026, 12, 6, 0, 0, 0) + b"acsp" + b"APPL" + b"\0" * 4 + b"\0" * 4 + b"\0" * 4
              + b"\0" * 8 + b"\0" * 4 + s15(0.9642) + s15(1.0) + s15(0.8249) + b"\0" * 4)
    header += b"\0" * (128 - len(header))
    return header + table + body


def doc(pages, catalog_extra=b"", header=b"1.7", font_objs=None, extra_objs=None, pages_extra=b"", resources_extra=b"", **kw):
    """pages: list of (page_dict_extra, content_bytes). Returns PDF bytes.
    Object layout: 1 catalog, 2 pages, 3 font F1, 4.. extra objects, then page/content pairs."""
    font_objs = font_objs or {b"F1": FONT}
    objs = [None, None]
    font_refs = b""
    for name, body in font_objs.items():
        objs.append(body)
        font_refs += b"/" + name + b" " + str(len(objs)).encode() + b" 0 R "
    for body in (extra_objs or []):
        objs.append(body)
    kids = []
    for extra, content in pages:
        page_num = len(objs) + 1
        kids.append(page_num)
        objs.append(None)  # page placeholder
        objs.append(stream(content))
        objs[page_num - 1] = (b"<< /Type /Page /Parent 2 0 R " + extra + b" /Resources << " + resources_extra + b"/Font << " + font_refs
                              + b">> >> /Contents " + str(page_num + 1).encode() + b" 0 R >>")
    objs[1] = (b"<< /Type /Pages " + pages_extra + b" /Kids [" + b" ".join(f"{k} 0 R".encode() for k in kids) + b"] /Count "
               + str(len(kids)).encode() + b" >>")
    objs[0] = b"<< /Type /Catalog /Pages 2 0 R" + catalog_extra + b" >>"
    return build(objs, header=header, **kw)


BOXES = [
    (50, 600, 100, 100, (255, 0, 0)),
    (200, 600, 100, 100, (0, 255, 0)),
    (350, 600, 100, 100, (0, 0, 255)),
    (50, 480, 100, 80, (255, 255, 0)),
]


def boxes_content(boxes, sentinel=b"SENTINEL 7731"):
    c = b""
    for x, y, w, h, rgb in boxes:
        c += ("%.4f %.4f %.4f rg %s %s %s %s re f\n" % (rgb[0] / 255, rgb[1] / 255, rgb[2] / 255, x, y, w, h)).encode()
    if sentinel:
        c += b"BT /F1 36 Tf 60 300 Td (" + sentinel + b") Tj ET\n"
    return c


def compressed_root_pdf():
    """Header 1.7; the catalog (/Version /2.0) lives in an object stream that
    an xref stream (FlateDecode, PNG Up predictor) indexes."""
    import zlib
    content = boxes_content([], sentinel=b"COMPRESSED ROOT")
    objs = {2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            3: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
            4: FONT}
    b = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
    offs = {}
    for n in (2, 3, 4):
        offs[n] = len(b)
        b += f"{n} 0 obj\n".encode() + objs[n] + b"\nendobj\n"
    offs[5] = len(b)
    b += b"5 0 obj\n<< /Length " + str(len(content)).encode() + b" >>\nstream\n" + content + b"\nendstream\nendobj\n"
    catalog = b"<< /Type /Catalog /Version /2.0 /Pages 2 0 R >>"
    header = b"1 0 "
    packed = zlib.compress(header + catalog)
    offs[6] = len(b)
    b += (b"6 0 obj\n<< /Type /ObjStm /N 1 /First " + str(len(header)).encode() + b" /Filter /FlateDecode /Length "
          + str(len(packed)).encode() + b" >>\nstream\n" + packed + b"\nendstream\nendobj\n")
    xref_at = len(b)
    rows = [bytes([0, 0, 0, 0, 0, 255, 255])]                      # object 0: free
    rows.append(bytes([2]) + (6).to_bytes(4, "big") + (0).to_bytes(2, "big"))   # object 1: in object stream 6, index 0
    for n in (2, 3, 4, 5, 6):
        rows.append(bytes([1]) + offs[n].to_bytes(4, "big") + (0).to_bytes(2, "big"))
    rows.append(bytes([1]) + xref_at.to_bytes(4, "big") + (0).to_bytes(2, "big"))  # object 7: this xref stream
    raw, prev = b"", bytes(7)
    for row in rows:                                                # PNG "Up" predictor
        raw += b"\x02" + bytes((row[i] - prev[i]) & 255 for i in range(7))
        prev = row
    data = zlib.compress(raw)
    b += (b"7 0 obj\n<< /Type /XRef /Size 8 /W [1 4 2] /Root 1 0 R /Filter /FlateDecode /DecodeParms << /Predictor 12 /Columns 7 >> /Length "
          + str(len(data)).encode() + b" >>\nstream\n" + data + b"\nendstream\nendobj\n")
    b += f"startxref\n{xref_at}\n%%EOF\n".encode()
    return bytes(b)


def ceil_px(points, dpi=150):
    from fractions import Fraction
    import math
    return math.ceil(Fraction(str(points)) * dpi / 72)


def fixtures():
    F = []
    letter = b"/MediaBox [0 0 612 792]"
    base = {"pages": 1, "mediabox": (0, 0, 612, 792), "size_150": (1275, 1650), "boxes": BOXES,
            "page_size": "612 x 792 pts (letter)", "pdf_version": "1.7", "text": ["SENTINEL 7731"], "opens": True}
    F.append(("k01_plain.pdf", doc([(letter, boxes_content(BOXES))]), dict(base)))
    t = dict(base, page_size="430 x 440 pts")
    F.append(("k02_cropbox.pdf", doc([(letter + b" /CropBox [40 280 470 720]", boxes_content(BOXES))]), t))
    t = dict(base, mediabox=(10.5, 20.25, 510.6, 760.95), size_150=(1042, 1544), page_size="500.1 x 740.7 pts",
             boxes=[(60.5, 620.25, 100, 100, (255, 0, 0))])
    F.append(("k03_fractional_origin.pdf", doc([(b"/MediaBox [10.5 20.25 510.6 760.95]", boxes_content(t["boxes"]))]), t))
    F.append(("k04_userunit.pdf", doc([(letter + b" /UserUnit 2.0", boxes_content(BOXES))]), dict(base)))
    for rot, size in ((90, (1650, 1275)), (180, (1275, 1650)), (270, (1650, 1275))):
        t = dict(base, size_150=size, rotate=rot, boxes=[])
        F.append((f"k05_rotate{rot}.pdf", doc([(letter + f" /Rotate {rot}".encode(), boxes_content(BOXES))]), t))
    t = dict(base, mediabox=(0, 0, 300.1, 400.1), size_150=(626, 834), page_size="300.1 x 400.1 pts", boxes=[], text=[])
    F.append(("k06_width_300_1.pdf", doc([(b"/MediaBox [0 0 300.1 400.1]", b"1 0 0 rg 0 0 300.1 400.1 re f\n")]), t))
    t = dict(base, mediabox=(0, 0, 300.48, 400), size_150=(626, 834), page_size="300.48 x 400 pts", boxes=[], text=[])
    F.append(("k07_width_300_48.pdf", doc([(b"/MediaBox [0 0 300.48 400]", b"")]), t))
    t = dict(base, mediabox=(0, 0, 300.49, 400), size_150=(627, 834), page_size="300.49 x 400 pts", boxes=[], text=[])
    F.append(("k08_width_300_49.pdf", doc([(b"/MediaBox [0 0 300.49 400]", b"")]), t))
    # Form field without appearance stream (drawn only with forms initialised).
    field = (b"<< /Type /Annot /Subtype /Widget /FT /Tx /T (name) /V (FORMVALUE 42) /Rect [60 150 400 200]"
             b" /F 4 /DA (/F1 24 Tf 0 0 1 rg) /P 5 0 R >>")
    acro = b" /AcroForm << /Fields [4 0 R] /NeedAppearances true /DR << /Font << /F1 3 0 R >> >> /DA (/F1 0 Tf 0 g) >>"
    pdf = doc([(letter + b" /Annots [4 0 R]", boxes_content(BOXES))], catalog_extra=acro, extra_objs=[field])
    F.append(("k09_form_noap.pdf", pdf, dict(base, form_pixels=(60, 150, 400, 200), text=["SENTINEL 7731", "FORMVALUE 42"])))
    # Catalog /Version above the header's.
    F.append(("k10_catalog_version.pdf", doc([(letter, boxes_content(BOXES))], catalog_extra=b" /Version /2.0"),
              dict(base, pdf_version="2.0")))
    # 12 pages (pdftoppm pads names to two digits) and 300 pages.
    # Page identity: page n carries a black square at x = 40·n (the subset check reads it back).
    pages12 = [(letter, boxes_content([(40 * i, 700, 20, 20, (0, 0, 0))], sentinel=f"PAGE {i} OF 12".encode())) for i in range(1, 13)]
    F.append(("k11_twelve_pages.pdf", doc(pages12), dict(base, pages=12, boxes=[(40, 700, 20, 20, (0, 0, 0))], text=["PAGE 1 OF 12"])))
    pages300 = [(letter, boxes_content([], sentinel=f"P{i}".encode())) for i in range(1, 301)]
    F.append(("k12_300_pages.pdf", doc(pages300), dict(base, pages=300, boxes=[], text=["P1"])))
    # A4.
    a4 = dict(base, mediabox=(0, 0, 595.276, 841.89), size_150=(1241, 1754), page_size="595.276 x 841.89 pts (A4)", boxes=[])
    F.append(("k13_a4.pdf", doc([(b"/MediaBox [0 0 595.276 841.89]", boxes_content([]))]), a4))
    # CMYK and ICC-based colour boxes (expected sRGB values).
    icc = (b"<< /N 3 /Alternate /DeviceRGB /Length %LEN% >>", icc_linear_srgb())
    cmyk = (b"0 1 1 0 k 50 600 100 100 re f\n"
            b"/CS0 cs 0 0 1 sc 200 600 100 100 re f\n"
            b"/CS0 cs 0.5 0.5 0.5 sc 350 600 100 100 re f\n")
    # 0/100/100/0 CMYK is the conventional process red, sRGB ≈ (237, 28, 36) through a press profile; a naive
    # 1-C/1-M/1-Y conversion (as Poppler without a profile) gives (255, 0, 0), ΔE2000 ≈ 5 away (a listed
    # difference in the comparison report, not a failure of the new renderer).
    t = dict(base, boxes=[(50, 600, 100, 100, (237, 28, 36)), (200, 600, 100, 100, (0, 0, 255)),
                          (350, 600, 100, 100, (188, 188, 188))], text=[])
    pdf = doc([(letter, cmyk)], extra_objs=[icc], resources_extra=b"/ColorSpace << /CS0 [/ICCBased 4 0 R] >> ")
    F.append(("k14_cmyk_icc.pdf", pdf, t))
    # CJK and Arabic sentinels through a ToUnicode map (no embedded font file).
    cmap = (b"/CIDInit /ProcSet findresource begin 12 dict begin begincmap /CMapName /Briglia-UCS def "
            b"/CMapType 2 def 1 begincodespacerange <0000> <FFFF> endcodespacerange 4 beginbfchar "
            b"<0001> <4E2D> <0002> <6587> <0003> <0645> <0004> <0631> endbfchar endcmap "
            b"CMapName currentdict /CMap defineresource pop end end")
    cid = (b"<< /Type /Font /Subtype /Type0 /BaseFont /BrigliaCID /Encoding /Identity-H "
           b"/DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /BrigliaCID "
           b"/CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> "
           b"/FontDescriptor << /Type /FontDescriptor /FontName /BrigliaCID /Flags 4 /FontBBox [0 0 1000 1000] "
           b"/ItalicAngle 0 /Ascent 1000 /Descent 0 /CapHeight 1000 /StemV 80 >> /DW 1000 >>] /ToUnicode 5 0 R >>")
    content = b"BT /F2 36 Tf 60 500 Td <00010002> Tj ET\nBT /F2 36 Tf 60 400 Td <00030004> Tj ET\n"
    # Arabic comes back in display order from some extractors: its truth is the letters, not their order.
    t = dict(base, boxes=[], text=["\u4e2d\u6587"], letters=["\u0645", "\u0631"])
    F.append(("k15_cjk_arabic.pdf", doc([(letter, content)], font_objs={b"F1": FONT, b"F2": cid}, extra_objs=[(b"<< /Length %LEN% >>", cmap)]), t))
    # Ink bounds: only boxes, so the union of everything drawn is known exactly.
    ink = [(100, 100, 200, 150, (0, 0, 0)), (350, 500, 100, 200, (0, 0, 0))]
    F.append(("k22_ink_bounds.pdf", doc([(letter, boxes_content(ink, sentinel=None))]),
              dict(base, boxes=ink, text=[], ink=(100, 100, 450, 700))))
    # A catalog inside a compressed object stream, found through an xref stream.
    F.append(("k23_compressed_root.pdf", compressed_root_pdf(), dict(base, boxes=[], text=[], pdf_version="2.0")))
    # An unused catalog with a higher /Version (not the trailer's /Root): the header's version stands.
    stray = b"<< /Type /Catalog /Version /2.0 /Pages 2 0 R >>"
    F.append(("k24_unused_catalog.pdf", doc([(letter, boxes_content(BOXES))], extra_objs=[stray]), dict(base, pdf_version="1.7")))
    # Boxes inherited from the page tree (no box on the page itself).
    inh = doc([(b"", boxes_content([], sentinel=b"INHERITED"))], pages_extra=b"/MediaBox [0 0 300 400]")
    F.append(("k25_inherited_mediabox.pdf", inh, dict(base, mediabox=(0, 0, 300, 400), size_150=(625, 834), page_size="300 x 400 pts",
                                                       boxes=[], text=["INHERITED"])))
    inh2 = doc([(b"", boxes_content([], sentinel=b"INHERITED"))], pages_extra=b"/MediaBox [0 0 300 400] /CropBox [10 20 210 320]")
    F.append(("k26_inherited_cropbox.pdf", inh2, dict(base, mediabox=(0, 0, 300, 400), size_150=(625, 834), page_size="200 x 300 pts",
                                                      boxes=[], text=[])))
    # A catalog whose nested dictionary mentions "/Version /2.0" inside a string: not the catalog's own entry.
    labels = b" /PageLabels << /Nums [0 << /P (draft /Version /2.0) >>] >>"
    F.append(("k27_nested_version_text.pdf", doc([(letter, boxes_content(BOXES))], catalog_extra=labels), dict(base, pdf_version="1.7")))
    # "endobj" inside a comment before the real /Version: the catalog goes on to its own ">>".
    F.append(("k30_endobj_in_comment.pdf", doc([(letter, boxes_content(BOXES))], catalog_extra=b" % endobj\n /Version /2.0"),
              dict(base, pdf_version="2.0")))
    # A comment inside a nested dictionary hides ">>" and "/Version /2.0" until the line ends.
    cmt = b" /ViewerPreferences << % >> /Version /2.0\n/DisplayDocTitle true >>"
    F.append(("k29_comment_in_nested_dict.pdf", doc([(letter, boxes_content(BOXES))], catalog_extra=cmt), dict(base, pdf_version="1.7")))
    # A blank page with a HIDDEN text field holding a long value: no page text.
    hidden = (b"<< /Type /Annot /Subtype /Widget /FT /Tx /T (h) /V (HIDDEN FIELD VALUE THAT IS NOT ON THE PAGE) "
              b"/Rect [60 150 400 200] /F 2 /DA (/F1 24 Tf 0 0 1 rg) /P 5 0 R >>")
    acro2 = b" /AcroForm << /Fields [4 0 R] /NeedAppearances true /DR << /Font << /F1 3 0 R >> >> /DA (/F1 0 Tf 0 g) >>"
    F.append(("k28_hidden_field.pdf", doc([(letter + b" /Annots [4 0 R]", b"")], catalog_extra=acro2, extra_objs=[hidden]),
              dict(base, boxes=[], text=[], chars=0)))
    # Encrypted: owner password only (opens and renders), and a user password (refused).
    F.append(("k16_owner_password.pdf", doc([(letter, boxes_content(BOXES))], enc=Encryption()), dict(base)))
    F.append(("k17_user_password.pdf", doc([(letter, boxes_content(BOXES))], enc=Encryption(user=b"user-7731")),
              dict(base, opens=False)))
    # A damaged cross-reference table PDFium repairs on load, and files that cannot open.
    F.append(("k18_broken_xref.pdf", doc([(letter, boxes_content(BOXES))], broken_xref=True), dict(base)))
    F.append(("k19_empty.pdf", b"", dict(base, opens=False)))
    whole = doc([(letter, boxes_content(BOXES))])
    F.append(("k20_truncated.pdf", whole[: len(whole) // 3], dict(base, opens=False)))
    F.append(("k21_not_a_pdf.pdf", b"%PDF-1.7\nthis is not a pdf at all\n" * 3, dict(base, opens=False)))
    return F


if __name__ == "__main__":
    import os
    import sys
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    for name, data, _ in fixtures():
        with open(os.path.join(out, name), "wb") as f:
            f.write(data)
    print(len(fixtures()), "fixtures in", out)
