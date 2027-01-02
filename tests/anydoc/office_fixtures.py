"""Synthetic Office, OpenDocument, Word 97 and PowerPoint 97 files, written with zipfile and
struct from literal content. The expected outputs are written by hand in office_cases.txt and
golden/office_*.out; nothing here is derived from the implementation."""
import io
from pathlib import Path
import struct
import zipfile

FIXTURES = Path(__file__).resolve().parents[2] / "odin/anydoc/office"
STAMP = (1980, 1, 1, 0, 0, 0)
DECLARATION = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\r\n'
END = 0xFFFFFFFE
FREE = 0xFFFFFFFF


def archive(members, method=zipfile.ZIP_DEFLATED):
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w") as z:
        for name, data in members:
            info = zipfile.ZipInfo(name, STAMP)
            info.create_system = 3
            z.writestr(info, data, method)
    return out.getvalue()


def document(body):
    return DECLARATION + "<w:document><w:body>" + body + "</w:body></w:document>"


def docx(body, *extra):
    return archive([("word/document.xml", document(body)), *extra])


def paragraph(text):
    return "<w:p><w:r><w:t>%s</w:t></w:r></w:p>" % text


def slide(text):
    return DECLARATION + "<p:sld><a:p><a:r><a:t>%s</a:t></a:r></a:p></p:sld>" % text


def compound(streams):
    """Sector 0 is the FAT, sector 1 the directory; each stream is padded to 4,096 bytes and
    uses 8 sectors. At most three streams."""
    assert len(streams) <= 3 and all(len(data) <= 4096 for _, data in streams)
    out = bytearray((2 + len(streams) * 8 + 1) * 512)
    out[:8] = bytes.fromhex("d0cf11e0a1b11ae1")
    for at, value in ((24, 0x3E), (26, 3), (28, 0xFFFE), (30, 9), (32, 6)):
        struct.pack_into("<H", out, at, value)
    for at, value in ((44, 1), (48, 1), (56, 4096), (60, END), (68, END), (76, 0)):
        struct.pack_into("<I", out, at, value)
    for i in range(1, 109):
        struct.pack_into("<I", out, 76 + i * 4, FREE)
    fat = [FREE] * 128
    fat[0], fat[1] = 0xFFFFFFFD, END
    for index in range(len(streams)):
        first = 2 + index * 8
        for i in range(8):
            fat[first + i] = END if i == 7 else first + i + 1
    struct.pack_into("<128I", out, 512, *fat)

    def entry(slot, name, kind, right, child, start, size):
        at = 1024 + slot * 128
        raw = name.encode("utf-16-le")
        out[at:at + len(raw)] = raw
        struct.pack_into("<HBB", out, at + 64, len(raw) + 2, kind, 1)
        struct.pack_into("<III", out, at + 68, FREE, right, child)
        struct.pack_into("<II", out, at + 116, start, size)

    entry(0, "Root Entry", 5, FREE, 1, END, 0)
    for index, (name, data) in enumerate(streams):
        first = 2 + index * 8
        entry(index + 1, name, 2, index + 2 if index + 1 < len(streams) else FREE, FREE, first, 4096)
        start = (first + 1) * 512
        out[start:start + len(data)] = data
    return bytes(out)


def word97(text):
    """One windows-1252 piece at byte 512 of the document stream."""
    word = bytearray(4096)
    struct.pack_into("<H", word, 0, 0xA5EC)
    word[512:512 + len(text)] = text
    table = struct.pack("<BIIIHIH", 2, 16, 0, len(text), 0, 0x40000000 | 1024, 0)
    struct.pack_into("<II", word, 0x1A2, 0, len(table))
    return compound([("WordDocument", bytes(word)), ("0Table", table)])


def record(options, kind, body):
    return struct.pack("<HHI", options, kind, len(body)) + body


def powerpoint97(records):
    """The records, then one filler record to the end of the 4,096 byte stream."""
    stream = b"".join(records)
    stream += record(0, 999, bytes(4096 - len(stream) - 8))
    return compound([("PowerPoint Document", stream)])


def rust(name):
    return (FIXTURES / ("synthetic-" + name)).read_bytes()


def rich_body():
    return (paragraph("Quarterly report")
            + '<w:p><w:r><w:t xml:space="preserve">Left </w:t><w:tab/><w:t>Right</w:t><w:br/>'
            + "<w:t>Next &amp; last</w:t></w:r></w:p><w:p/>"
            + "<w:p><w:r><w:instrText>PAGE</w:instrText><w:t>東京</w:t></w:r></w:p>")


def sparse_xlsx():
    shared = "<sst><si><t>Name</t></si><si><t>Total</t></si></sst>"
    first = ('<worksheet><sheetData><row r="1"><c r="A1" t="s"><v>0</v></c><c r="C1" t="s"><v>1</v></c></row>'
             '<row r="2"><c r="B2"><v>42</v></c></row><row r="3"/>'
             '<row r="4"><c r="A4" t="inlineStr"><is><t>end</t></is></c></row></sheetData></worksheet>')
    second = '<worksheet><sheetData><row><c t="str"><v>second</v></c></row></sheetData></worksheet>'
    return archive([("xl/worksheets/sheet2.xml", second), ("xl/sharedStrings.xml", shared),
                    ("xl/worksheets/sheet1.xml", first)])


def flagged(data, member, flags):
    """Set the general purpose flags of one member in its local and central headers."""
    patched = bytearray(data)
    end = data.rindex(b"PK\x05\x06")
    pos, = struct.unpack_from("<I", data, end + 16)
    name_length, = struct.unpack_from("<H", data, pos + 28)
    local, = struct.unpack_from("<I", data, pos + 42)
    assert data[pos + 46:pos + 46 + name_length] == member.encode()
    struct.pack_into("<H", patched, pos + 8, flags)
    struct.pack_into("<H", patched, local + 6, flags)
    return bytes(patched)


def bad_crc():
    data = archive([("word/document.xml", document(paragraph("checksum")))], zipfile.ZIP_STORED)
    assert data.count(b"checksum") == 1
    return data.replace(b"checksum", b"checksun")


def files():
    """Every input named in office_cases.txt."""
    order = (10, 2, 11, 1, 3, 4, 5, 6, 7, 8, 9)
    return {
        "rust.docx": rust("structured.docx"),
        "rust.pptx": rust("structured.pptx"),
        "rust.odt": rust("structured.odt"),
        "rust.ods": rust("structured.ods"),
        "rust.odp": rust("structured.odp"),
        "shared.xlsx": rust("shared-strings.xlsx"),
        "cells.xlsx": rust("cells.xlsx"),
        "rich.docx": docx(rich_body()),
        "MACRO.DOCM": docx(paragraph("macro body"), ("word/vbaProject.bin", b"\x00\x01binary")),
        "eleven.pptx": archive([("ppt/slides/slide%d.xml" % n, slide("slide %d" % n)) for n in order]),
        "SHOW.PPSX": archive([("ppt/slides/slide1.xml", slide("Opening")), ("ppt/slides/slide2.xml", slide("Closing"))]),
        "sparse.xlsx": sparse_xlsx(),
        "letter.doc": word97(b"Dear reader,\rThis is a letter.\rRegards \x96 N"),
        "talk.ppt": powerpoint97([record(0xF, 1000, record(0, 4000, "Opening talk".encode("utf-16-le"))),
                                  record(0, 4008, b"Second line\rmore")]),
        "empty.docx": docx("<w:p/>"),
        "locked.docx": compound([("EncryptedPackage", b"sealed")]),
        "flag1.docx": flagged(docx(paragraph("secret")), "word/document.xml", 1),
        "old.xls": compound([("Workbook", b"\x09\x08\x00\x00")]),
        "renamed.docx": b"plain text, not a document\n",
        "book.xlsb": archive([("xl/workbook.bin", b"\x00")]),
        "badcrc.docx": bad_crc(),
        "doctype.docx": archive([("word/document.xml", "<!DOCTYPE w><w:document/>")]),
        "nopart.docx": archive([("word/other.xml", document(paragraph("elsewhere")))]),
        "bomb.docx": archive([("word/document.xml", b"<w:document>" + b" " * 32_000_001)]),
    }
