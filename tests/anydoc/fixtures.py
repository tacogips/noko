"""Synthetic Anydoc fixtures, built from literal bytes only. No customer data, no network.

`build(directory)` writes every input of tests/anydoc/cases.txt into an existing private
directory (mode 0700) with owner-only files, plus the hostile special files (symlink,
FIFO, hard links, public mode, directory). Expected outputs live in tests/anydoc/golden
and are written by hand; nothing here is derived from the implementation."""
import hashlib
import os
from pathlib import Path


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
    for name, data in FILES.items():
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
