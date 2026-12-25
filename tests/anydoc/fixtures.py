"""Synthetic Anydoc fixtures, built from literal bytes only. No customer data, no network.

`build(directory)` writes every input of tests/anydoc/cases.txt into an existing private
directory (mode 0700) with owner-only files, plus the hostile special files (symlink,
FIFO, hard links, public mode, directory). Expected outputs live in tests/anydoc/golden
and are written by hand; nothing here is derived from the implementation."""
import hashlib
import io
import os
from pathlib import Path
import struct
import zipfile

import office_fixtures


def build_pdf(objects, header=b"%PDF-1.7\n", trailer=b""):
    out = bytearray(header)
    offsets = {}
    for num in sorted(objects):
        offsets[num] = len(out)
        out += b"%d 0 obj\n" % num + objects[num] + b"\nendobj\n"
    size = max(objects) + 1
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % size
    for num in range(1, size):
        if num in offsets:
            out += b"%010d 00000 n \n" % offsets[num]
        else:  # gap in object numbers: free entry keeps the table contiguous
            out += b"0000000000 65535 f \n"
    out += b"trailer\n<< /Size %d /Root 1 0 R %s>>\nstartxref\n%d\n%%%%EOF\n" % (size, trailer, xref)
    return bytes(out)


def stream(data):
    return b"<< /Length %d >>\nstream\n" % len(data) + data + b"\nendstream"


def text_pdf(pages):
    """One Helvetica text line per page."""
    kids = b" ".join(b"%d 0 R" % (10 + i) for i in range(len(pages)))
    objects = {
        1: b"<< /Type /Catalog /Pages 2 0 R >>",
        2: b"<< /Type /Pages /Kids [" + kids + b"] /Count %d >>" % len(pages),
        3: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    }
    for i, text in enumerate(pages):
        objects[10 + i] = (b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] "
                           b"/Resources << /Font << /F1 3 0 R >> >> /Contents %d 0 R >>" % (30 + i))
        objects[30 + i] = stream(b"BT /F1 12 Tf 20 50 Td (" + text + b") Tj ET")
    return build_pdf(objects)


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


PAD = bytes.fromhex("28BF4E5E4E758A4164004E56FFFA01082E2E00B6D0683E802F0CA9FE6453697A")


def locked_pdf(user_password=b"user-secret"):
    """Standard security handler V1 R2 (RC4 40 bit) with a non-empty user password."""
    def pad(pw):
        return (pw + PAD)[:32]
    okey = hashlib.md5(pad(b"owner-secret")).digest()[:5]
    o_entry = rc4(okey, pad(user_password))
    p_value = -4
    file_id = hashlib.md5(b"synthetic-id").digest()
    key = hashlib.md5(pad(user_password) + o_entry + (p_value & 0xFFFFFFFF).to_bytes(4, "little") + file_id).digest()[:5]
    u_entry = rc4(key, PAD)
    obj_key = hashlib.md5(key + (4).to_bytes(3, "little") + (0).to_bytes(2, "little")).digest()[:10]
    content = rc4(obj_key, b"BT /F1 12 Tf 30 80 Td (Secret) Tj ET")
    objs = {
        1: b"<< /Type /Catalog /Pages 2 0 R >>",
        2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        3: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R "
           b"/Resources << /Font << /F1 6 0 R >> >> >>",
        4: stream(content),
        5: (b"<< /Filter /Standard /V 1 /R 2 /P %d /O <%s> /U <%s> >>"
            % (p_value, o_entry.hex().encode(), u_entry.hex().encode())),
        6: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    }
    ident = file_id.hex().encode()
    return build_pdf(objs, trailer=b"/Encrypt 5 0 R /ID [<%s><%s>] " % (ident, ident))


# ---- EPUB ------------------------------------------------------------------------------
# Deterministic ZIP books: fixed timestamps, stored `mimetype` first, no extra fields, no
# data descriptors. The shape follows the pinned reader's own producer (a Japanese
# directory, a nav or NCX table, spine rows that repeat). Nothing is taken from the Odin code.
EPUB_MIME = b"application/epub+zip"
EPUB_STAMP = (1980, 1, 1, 0, 0, 0)
EPUB_DIR = "本/"
EPUB_CONTAINER = ('<?xml version="1.0"?><container><rootfiles><rootfile full-path="本/book.opf" '
                  'media-type="application/oebps-package+xml"/></rootfiles></container>')
EPUB_NAV = ('<nav epub:type="toc"><ol><li><a href="a.xhtml">One</a></li>'
            '<li><a href="b.xhtml">Two</a></li></ol></nav>')
EPUB_NCX = ('<ncx><navMap>'
            '<navPoint id="a"><navLabel><text>One</text></navLabel><content src="a.xhtml"/></navPoint>'
            '<navPoint id="b"><navLabel><text>Two</text></navLabel><content src="b.xhtml"/></navPoint>'
            '</navMap></ncx>')
CHAPTER_A = "<p>春</p>"
CHAPTER_B = "<p>海</p>"


def epub_opf(spine, ncx=False):
    items = ('<item id="a" href="a.xhtml" media-type="application/xhtml+xml"/>'
             '<item id="b" href="b.xhtml" media-type="application/xhtml+xml"/>')
    toc = ""
    if ncx:
        items += '<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>'
        toc = ' toc="ncx"'
    else:
        items += '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>'
    refs = "".join('<itemref idref="%s"/>' % ref for ref in spine)
    return '<package version="3.0"><manifest>%s</manifest><spine%s>%s</spine></package>' % (items, toc, refs)


def build_epub(spine=("a", "b", "a"), a=CHAPTER_A, b=CHAPTER_B, ncx=False, body=zipfile.ZIP_DEFLATED,
               container=EPUB_CONTAINER, mime=EPUB_MIME):
    """Archive order is container, OPF, B, A, table: B comes before A while the spine is A, B, A."""
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w") as z:
        def put(name, data, method):
            info = zipfile.ZipInfo(name, EPUB_STAMP)
            info.create_system = 3
            z.writestr(info, data, method)
        put("mimetype", mime, zipfile.ZIP_STORED)
        put("META-INF/container.xml", container, body)
        put(EPUB_DIR + "book.opf", epub_opf(spine, ncx), body)
        put(EPUB_DIR + "b.xhtml", b, body)
        put(EPUB_DIR + "a.xhtml", a, body)
        put(EPUB_DIR + ("toc.ncx" if ncx else "nav.xhtml"), EPUB_NCX if ncx else EPUB_NAV, body)
    return out.getvalue()


def zip_members(data):
    """Central directory rows: name -> (central flag offset, local flag offset)."""
    end = data.rindex(b"PK\x05\x06")
    count, = struct.unpack_from("<H", data, end + 10)
    pos, = struct.unpack_from("<I", data, end + 16)
    rows = {}
    for _ in range(count):
        name_len, extra_len, comment_len = struct.unpack_from("<HHH", data, pos + 28)
        local, = struct.unpack_from("<I", data, pos + 42)
        name = data[pos + 46:pos + 46 + name_len].decode()
        rows[name] = (pos + 8, local + 6)
        pos += 46 + name_len + extra_len + comment_len
    return rows


def with_flags(data, member, flags):
    """Set the general purpose flags of one member in both its local and central headers."""
    patched = bytearray(data)
    for at in zip_members(data)[member]:
        struct.pack_into("<H", patched, at, flags)
    return bytes(patched)


def stored_book(**kwargs):
    return build_epub(body=zipfile.ZIP_STORED, **kwargs)


def corrupt_chapter_crc(data):
    """Same-length edit of a stored chapter body, so the member CRC no longer matches."""
    target = "<p>海</p>".encode()
    assert data.count(target) == 1
    return data.replace(target, "<p>洋</p>".encode())


def long_book(units=2000):
    return build_epub(spine=("a",), a="<p>" + "あ" * units + "</p>")


SPRING = build_epub()
EPUB_FILES = {
    "春.epub": SPRING,
    "Mixed.EpUb": SPRING,
    "ncx.epub": stored_book(ncx=True),
    "renamed.zip": SPRING,
    "renamed.txt": SPRING,
    "plain.epub": b"plain text with a book suffix\n",
    "pk8.epub": b"PK\x03\x04" + bytes(4),
    "pk57.epub": SPRING[:57],
    "spoof.epub": build_epub(mime=b"application/epub+zi!"),
    "flags1.epub": with_flags(SPRING, "mimetype", 0x0001),
    "flags8.epub": with_flags(SPRING, "mimetype", 0x0008),
    "flags800.epub": with_flags(SPRING, "mimetype", 0x0800),
    "badopf.epub": build_epub(spine=("a", "missing", "a")),
    "traversal.epub": build_epub(container=EPUB_CONTAINER.replace("本/book.opf", "../book.opf")),
    "encrypted.epub": with_flags(SPRING, EPUB_DIR + "b.xhtml", 0x0001),
    "badcrc.epub": corrupt_chapter_crc(stored_book()),
    "empty.epub": build_epub(a="<p></p>", b="<p></p>"),
    "long.epub": long_book(),
    # Occurrence limit: 1,024 rows convert, 1,025 are refused before any import is priced.
    "rows1024.epub": build_epub(spine=("a",) * 1024),
    "rows1025.epub": build_epub(spine=("a",) * 1025),
    # High expansion from a few kilobytes: 200 repeats of one 1 MiB chapter exceed the
    # 128 MiB summed spine limit, and one 20 MiB chapter exceeds the 8 MiB chapter limit.
    "over_spine.epub": build_epub(spine=("a",) * 200, a="<p>" + "x" * ((1 << 20) - 7) + "</p>"),
    "bomb.epub": build_epub(spine=("a",), a="<p>" + "x" * (20 << 20) + "</p>"),
}
for _ in range(10):
    EPUB_FILES["ten-%d.epub" % _] = SPRING


SAMPLE_RTF = (b"{\\rtf1\\ansi{\\fonttbl{\\f0 Arial;}}{\\colortbl;\\red255\\green0\\blue0;}"
              b"{\\stylesheet{\\s0 hidden;}}{\\info{\\title Secret}}{\\*\\generator Hidden;}"
              b"Caf\\'e9 and \\u9731? \\uc2\\u233?? end\\par Second line}")

FILES = {
    "basic.csv": b"name,value\nalpha,42\n",
    "quoted.csv": b'id,note\n1,"a|b"\n2,"line1\nline2"\n3,"say ""hi"""\n4,back\\slash\n',
    "japanese.csv": "名前,値\n日本語,42\n".encode(),
    "crlf_bom.csv": b"\xef\xbb\xbfa,b\r\n1,2\r\n",
    "header_only.csv": b"x,y",
    "ragged.csv": b"a,b,c\n1\n",
    "empty.csv": b"",
    "badquote.csv": b'a"b\n',
    "unterminated.csv": b'"abc',
    "control.txt": b"a\x01b",
    "cut_utf8.txt": b"ok\xe6\x97",
    "notes.txt": "line1\r\nline2\r\n日本語\n".encode(),
    "readme.md": b"\xef\xbb\xbf# Title\n\n* item | pipe\n",
    "sample.rtf": SAMPLE_RTF,
    "bad.rtf": b"{\\rtf1 abc",
    "fake.pdf": b"hello, not a pdf\n",
    "three.pdf": text_pdf([b"Alpha One", b"Beta Two", b"Gamma Three"]),
    "locked.pdf": locked_pdf(),
    "garbage.pdf": b"%PDF-1.7\n" + bytes((65 + (k * 7) % 26) for k in range(400)),
    "sheet.xlsx": b"PK\x03\x04" + bytes(60),
    "report.docx": b"PK\x03\x04" + bytes(60),
    "book.epub": b"PK\x03\x04" + bytes(60),
    "legacy.doc": b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1" + bytes(60),
    "noext": b"plain words without a suffix\n",
    "data.bin": b"\x00\x01\x02\x03",
    "zipped.txt": b"PK\x03\x04" + bytes(60),
    "jp.txt": "日本語".encode(),
    "swap.csv": b"a,b\n1,2\n",
    "other.csv": b"c,d\n3,4\n",
}


def build(directory):
    d = Path(directory)
    os.chmod(d, 0o700)
    for name, data in {**FILES, **EPUB_FILES, **office_fixtures.files()}.items():
        p = d / name
        p.write_bytes(data)
        os.chmod(p, 0o600)
    (d / "link.csv").symlink_to("basic.csv")
    os.mkfifo(d / "fifo.csv", 0o600)
    (d / "hard_src.dat").write_bytes(b"x,y\n")
    os.chmod(d / "hard_src.dat", 0o600)
    os.link(d / "hard_src.dat", d / "hard_a.csv")
    os.link(d / "hard_src.dat", d / "hard_b.csv")
    (d / "public.csv").write_bytes(b"a,b\n")
    os.chmod(d / "public.csv", 0o644)
    (d / "adir.csv").mkdir(mode=0o700)
