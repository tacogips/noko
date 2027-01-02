"""Offline executable tests for `noko pdf outline` (impl-plans/noko-outline/design.md).

Usage: python outline_check.py ABSOLUTE_PATH_TO_NOKO

The real binary reads hand-authored, regular, unencrypted PDF files whose bytes
are assembled here with computed cross-reference offsets. Every expected line
is written out below by hand; no expectation is produced by the program under
test, and no JSON encoder is used for the expected bytes. Encrypted files are
used only to prove that they are refused. There is no network, GUI, credential,
real-world sample or package install. Standard library only.
"""
import atexit
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

if len(sys.argv) != 2 or not os.path.isabs(sys.argv[1]) or not os.access(sys.argv[1], os.X_OK):
    sys.exit("usage: outline_check.py ABSOLUTE_PATH_TO_NOKO")
BIN = sys.argv[1]
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from odin_paths import build_dir

BASE = ROOT / ".raven" / "noko-pdfcli"
BASE.mkdir(parents=True, exist_ok=True)
WORK = Path(tempfile.mkdtemp(prefix="outline-SYNTHETIC-OUTLINE-MARKER-", dir=BASE))
FX = WORK / "fx"
CWD = WORK / "cwd"
FX.mkdir()
CWD.mkdir()
RUN_TMP = tempfile.TemporaryDirectory(prefix="pdf-outline-", dir=build_dir(ROOT))
RUN_DIR = Path(RUN_TMP.name).resolve()
ENV = {
    "PATH": "/usr/bin:/bin",
    "NOKO_PDF_PASSWORD": "canary-password",
    "HOME": str(RUN_DIR / "no-such-home"),
    "TMPDIR": str(RUN_DIR),
    "TMP": str(RUN_DIR),
    "TEMP": str(RUN_DIR),
}
SHAPE = re.compile(r"\A(noko: (usage|error): [^\n]+\n|noko: try 'noko pdf --help'\n)*\Z")
failures = []
checked = 0


def cleanup():
    try:
        os.chmod(FX / "noread.pdf", 0o644)
    except OSError:
        pass
    shutil.rmtree(WORK, ignore_errors=True)
    RUN_TMP.cleanup()


atexit.register(cleanup)


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}")


# --- fixture builder ------------------------------------------------------------------

def build_pdf(objects, trailer=b""):
    out = bytearray(b"%PDF-1.7\n")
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
        else:
            out += b"0000000000 65535 f \n"
    out += b"trailer\n<< /Size %d /Root 1 0 R %s>>\nstartxref\n%d\n%%%%EOF\n" % (size, trailer, xref)
    return bytes(out)


def doc(items, *, outlines=b"<< /Type /Outlines /First 7 0 R >>", catalog=b"", with_outlines=True, trailer=b""):
    """Three pages are objects 3, 4 and 5; the outline root is object 6; items start at 7."""
    objs = {
        1: b"<< /Type /Catalog /Pages 2 0 R " + (b"/Outlines 6 0 R " if with_outlines else b"") + catalog + b" >>",
        2: b"<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>",
        3: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >>",
        4: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >>",
        5: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >>",
    }
    if with_outlines:
        objs[6] = outlines
    objs.update(items)
    return build_pdf(objs, trailer)


def write(name, data):
    (FX / name).write_bytes(data)
    return str(FX / name)


def head(count):
    return b'{"schema":"noko.pdf.outline/1","pageCount":%d,"items":[' % count


# --- fixtures and their hand-written answers ---------------------------------------------

TREE = {
    7: b"<< /Title <FEFF65E5672C8A9E> /Dest [3 0 R /Fit] /First 8 0 R /Last 8 0 R /Next 9 0 R /Parent 6 0 R >>",
    8: rb'<< /Title (Q"q" \\S) /Dest [4 0 R /Fit] /Parent 7 0 R >>',
    9: b"<< /Title <EFBBBFE697A5E69CAC> /Dest [5 0 R /XYZ 0 0 0] /Next 10 0 R /Parent 6 0 R >>",
    10: rb"<< /Title (tab\there\001ctl) /Dest /nowhere /Next 11 0 R /Parent 6 0 R >>",
    11: b"<< /Title (dup) /Dest [3 0 R /Fit] /Next 12 0 R /Parent 6 0 R >>",
    12: b"<< /Title (dup) /Next 13 0 R /Parent 6 0 R >>",
    # U+2028 (LINE SEPARATOR) is built from its UTF-16 code unit; the expected output
    # below spells the six ASCII bytes of the JSON escape and holds no raw separator.
    13: b"<< /Title <FEFF004120280042> /Next 14 0 R /Parent 6 0 R >>",
    14: b"<< /Title <FEFF0058007F0059> /Parent 6 0 R >>",
}
TREE_OUT = (
    head(3)
    + r'{"title":"日本語","level":0,"page":1},'.encode()
    + rb'{"title":"Q\"q\" \\S","level":1,"page":2},'
    + r'{"title":"日本","level":0,"page":3},'.encode()
    + rb'{"title":"tab\there\u0001ctl","level":0,"page":null},'
    + rb'{"title":"dup","level":0,"page":1},'
    + rb'{"title":"dup","level":0,"page":null},'
    + b'{"title":"A\x5cu2028B","level":0,"page":null},'
    + rb'{"title":"X\u007fY","level":0,"page":null}'
    + b"]}\n"
)
TREE_VALUES = [
    ("日本語", 0, 1), ('Q"q" \\S', 1, 2), ("日本", 0, 3), ("tab\there\x01ctl", 0, None),
    ("dup", 0, 1), ("dup", 0, None), ("A\N{LINE SEPARATOR}B", 0, None), ("X\x7fY", 0, None),
]

EDGES = {
    7: b"<< /Title (first) /Dest [3 0 R /Fit] /Next 8 0 R >>",
    8: b"<< /Title (last) /Dest [5 0 R /Fit] >>",
}
EDGES_OUT = head(3) + b'{"title":"first","level":0,"page":1},{"title":"last","level":0,"page":3}]}\n'

DESTS = {
    7: b"<< /Title (dict-named) /Dest /chap /Next 8 0 R >>",
    8: b"<< /Title (tree-named) /Dest (named) /Next 9 0 R >>",
    9: b"<< /Title (goto) /A << /S /GoTo /D [4 0 R /Fit] >> /Next 10 0 R >>",
    10: b"<< /Title (goto-named) /A << /S /GoTo /D (named) >> /Next 11 0 R >>",
    11: b"<< /Title (remote) /A << /S /GoToR /F (other.pdf) /D [0 /Fit] >> /Next 12 0 R >>",
    12: b"<< /Title (non-page) /Dest [6 0 R /Fit] /Next 13 0 R >>",
    13: b"<< /Title (dangling) /Dest [99 0 R /Fit] /Next 14 0 R >>",
    14: b"<< /Title (uri) /A << /S /URI /URI (https://example.invalid/) >> /Next 15 0 R >>",
    15: b"<< /Title (none) >>",
}
DESTS_CATALOG = b"/Dests << /chap [4 0 R /Fit] >> /Names << /Dests << /Names [(named) [5 0 R /Fit]] >> >>"
DESTS_OUT = (
    head(3)
    + b'{"title":"dict-named","level":0,"page":2},{"title":"tree-named","level":0,"page":3},'
    + b'{"title":"goto","level":0,"page":2},{"title":"goto-named","level":0,"page":3},'
    + b'{"title":"remote","level":0,"page":null},{"title":"non-page","level":0,"page":null},'
    + b'{"title":"dangling","level":0,"page":null},{"title":"uri","level":0,"page":null},'
    + b'{"title":"none","level":0,"page":null}]}\n'
)

CYCLE = {
    7: b"<< /Title (A) /Dest [3 0 R /Fit] /First 8 0 R >>",
    8: b"<< /Title (B) /Dest [4 0 R /Fit] /First 7 0 R /Next 7 0 R >>",
}
CYCLE_OUT = head(3) + b'{"title":"A","level":0,"page":1},{"title":"B","level":1,"page":2}]}\n'

# Seventeen nested items: levels 0 through 15 are kept, level 16 is skipped.
DEPTH = {}
for k in range(17):
    nxt = b" /First %d 0 R" % (8 + k) if k < 16 else b""
    DEPTH[7 + k] = b"<< /Title (L%d) /Dest [3 0 R /Fit]%s >>" % (k, nxt)
DEPTH_OUT = head(3) + b",".join(b'{"title":"L%d","level":%d,"page":1}' % (k, k) for k in range(16)) + b"]}\n"

UNTITLED = {
    7: b"<< /Dest [3 0 R /Fit] /First 8 0 R >>",
    8: b"<< /Title (kid) /Dest [4 0 R /Fit] >>",
}
UNTITLED_OUT = head(3) + b'{"title":"kid","level":1,"page":2}]}\n'

EMPTY_OUT = head(3) + b"]}\n"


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


def encrypted_doc(user_password):
    """Standard handler V1 R2 around an ordinary outline. Only its refusal is tested."""
    def pad(pw):
        return (pw + PAD)[:32]

    o_entry = rc4(hashlib.md5(pad(b"owner-secret")).digest()[:5], pad(user_password))
    p_value = -4
    file_id = hashlib.md5(b"synthetic-id").digest()
    key = hashlib.md5(pad(user_password) + o_entry + (p_value & 0xFFFFFFFF).to_bytes(4, "little") + file_id).digest()[:5]
    u_entry = rc4(key, PAD)
    items = dict(EDGES)
    items[30] = (b"<< /Filter /Standard /V 1 /R 2 /P %d /O <%s> /U <%s> >>"
                 % (p_value, o_entry.hex().encode(), u_entry.hex().encode()))
    ident = file_id.hex().encode()
    return doc(items, trailer=b"/Encrypt 30 0 R /ID [<%s><%s>] " % (ident, ident))


PATHS = {
    "tree": write("tree.pdf", doc(TREE)),
    "edges": write("edges.pdf", doc(EDGES)),
    "dests": write("dests.pdf", doc(DESTS, catalog=DESTS_CATALOG)),
    "cycle": write("cycle.pdf", doc(CYCLE)),
    "depth": write("depth.pdf", doc(DEPTH)),
    "untitled": write("untitled.pdf", doc(UNTITLED)),
    "empty-root": write("empty-root.pdf", doc({}, outlines=b"<< /Type /Outlines >>")),
    "no-outlines": write("no-outlines.pdf", doc({}, with_outlines=False)),
    "dangling-first": write("dangling-first.pdf", doc({}, outlines=b"<< /Type /Outlines /First 99 0 R >>")),
}
LOCKED = write("locked.pdf", encrypted_doc(b"user-secret"))
OPEN = write("open.pdf", encrypted_doc(b""))
GARBAGE = write("garbage.pdf", b"%PDF-1.7\n" + bytes((65 + (k * 7) % 26) for k in range(400)))
NOHEADER = write("noheader.bin", b"this is not a pdf at all\n" * 20)
EMPTY_FILE = write("empty.pdf", b"")
with open(FX / "big.pdf", "wb") as f:
    f.write(b"%PDF-1.7\n")
    f.truncate(67108865)
BIG = str(FX / "big.pdf")
MISSING = str(FX / "missing.pdf")
(FX / "dir.pdf").mkdir()
os.symlink(PATHS["edges"], FX / "link.pdf")
os.mkfifo(FX / "fifo.pdf")
(FX / "-odd.pdf").write_bytes((FX / "edges.pdf").read_bytes())
(FX / "realdir").mkdir()
(FX / "realdir" / "inner.pdf").write_bytes((FX / "edges.pdf").read_bytes())
os.symlink(FX / "realdir", FX / "linkdir")
NOREAD = FX / "noread.pdf"
NOREAD.write_bytes((FX / "edges.pdf").read_bytes())
os.chmod(NOREAD, 0)


def run(args, timeout=60):
    proc = subprocess.Popen([BIN, *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, env=ENV, cwd=CWD)
    killed = []
    timer = threading.Timer(timeout, lambda: (killed.append(True), proc.kill()))
    timer.start()
    try:
        out = proc.stdout.read()
        err = proc.stderr.read()
        proc.wait()
    finally:
        timer.cancel()
    result = subprocess.CompletedProcess([BIN, *args], proc.returncode, out, err)
    result.killed = bool(killed)
    return result


def expect(proc, code, what, out=None, names=()):
    check(not proc.killed, f"{what}: ran past its time limit")
    check(proc.returncode == code, f"{what}: exit {proc.returncode}, wanted {code}")
    if out is not None:
        check(proc.stdout == out, f"{what}: stdout {proc.stdout!r}, wanted {out!r}")
    err = proc.stderr.decode("utf-8", "replace")
    check(SHAPE.match(err) is not None, f"{what}: stderr has an unexpected shape")
    for text in ("SYNTHETIC-OUTLINE-MARKER", str(WORK), "/", *names):
        check(text not in err, f"{what}: stderr leaked {text!r}")
    if code == 0:
        check(err == "", f"{what}: stderr must be empty on success")
    else:
        check(proc.stdout == b"", f"{what}: stdout must be empty on failure")


# --- success: exact bytes, twice, plus decoded values ----------------------------------------

for name, want in (
    ("tree", TREE_OUT), ("edges", EDGES_OUT), ("dests", DESTS_OUT), ("cycle", CYCLE_OUT),
    ("depth", DEPTH_OUT), ("untitled", UNTITLED_OUT), ("empty-root", EMPTY_OUT),
    ("no-outlines", EMPTY_OUT), ("dangling-first", EMPTY_OUT),
):
    first = run(["pdf", "outline", PATHS[name]])
    expect(first, 0, f"outline {name}", out=want)
    second = run(["pdf", "outline", PATHS[name]])
    check(second.stdout == first.stdout, f"outline {name}: the same bytes twice")
    check(first.stdout.count(b"\n") == 1 and first.stdout.endswith(b"\n"), f"outline {name}: one line")

decoded = json.loads(run(["pdf", "outline", PATHS["tree"]]).stdout)
check(list(decoded) == ["schema", "pageCount", "items"], "tree: key order")
check(decoded["schema"] == "noko.pdf.outline/1" and decoded["pageCount"] == 3, "tree: header values")
check([tuple(r.values()) for r in decoded["items"]] == TREE_VALUES, "tree: decoded rows")
check(all(list(r) == ["title", "level", "page"] for r in decoded["items"]), "tree: row key order")
depth = json.loads(run(["pdf", "outline", PATHS["depth"]]).stdout)
check([r["level"] for r in depth["items"]] == list(range(16)), "depth 15 survives and 16 is skipped")
check("L16".encode() not in run(["pdf", "outline", PATHS["depth"]]).stdout, "level 16 title is absent")
expect(run(["pdf", "outline", "--", str(FX / "-odd.pdf")]), 0, "outline -- operand", out=EDGES_OUT)

# --- refusals ---------------------------------------------------------------------------------

expect(run(["pdf", "outline", LOCKED]), 6, "locked encrypted", names=("locked.pdf",))
expect(run(["pdf", "outline", OPEN]), 6, "encrypted with an empty user password", names=("open.pdf",))
expect(run(["pdf", "outline", GARBAGE]), 4, "garbage after a header", names=("garbage.pdf",))
expect(run(["pdf", "outline", NOHEADER]), 4, "no header", names=("noheader.bin",))
expect(run(["pdf", "outline", EMPTY_FILE]), 4, "empty file", names=("empty.pdf",))
expect(run(["pdf", "outline", BIG]), 5, "file over 64 MiB", names=("big.pdf",))
expect(run(["pdf", "outline", MISSING]), 7, "missing file", names=("missing.pdf",))
expect(run(["pdf", "outline", str(FX / "dir.pdf")]), 3, "directory", names=("dir.pdf",))
expect(run(["pdf", "outline", str(FX / "link.pdf")]), 3, "symlink leaf", names=("link.pdf",))
expect(run(["pdf", "outline", str(FX / "fifo.pdf")]), 3, "fifo", names=("fifo.pdf",))

expect(run(["pdf", "outline", str(NOREAD)]), 7, "mode 000 file", names=("noread.pdf",))
expect(run(["pdf", "outline", str(FX / "linkdir" / "inner.pdf")]), 0, "symlinked parent directory", out=EDGES_OUT)

# --- usage and help ---------------------------------------------------------------------------

E = PATHS["edges"]
for args in (
    ["pdf", "outline"], ["pdf", "outline", E, E], ["pdf", "outline", "--pages", "1", E],
    ["pdf", "outline", "--max-text-bytes", "5", E], ["pdf", "outline", "--password", "x", E],
    ["pdf", "outline", "--password-file", "x", E], ["pdf", "outline", "--password-stdin", E],
    ["pdf", "outline", "--bogus", E], ["pdf", "outline", "-"], ["pdf", "outline", "https://example.invalid/a.pdf"],
    ["pdf", "outline", ""],
):
    expect(run(args), 2, f"usage {args[2:]}", names=("edges.pdf",))

pdf_help = run(["pdf", "--help"])
expect(pdf_help, 0, "pdf --help")
for args in (["pdf", "outline", "--help"], ["pdf", "outline", "-h"]):
    proc = run(args)
    expect(proc, 0, f"help {args}")
    check(proc.stdout == pdf_help.stdout, f"help {args}: the shared text")
for needle in (b"noko pdf outline FILE", b"level", b"null", b"empty list", b"20000", b"16 MiB"):
    check(needle in pdf_help.stdout, f"help mentions {needle!r}")
root = run(["--help"])
expect(root, 0, "root help")
check(b"noko.pdf.outline" in root.stdout and b"noko pdf outline FILE" in root.stdout, "root help lists the outline entry")
check(root.stdout.index(b"noko.pdf.text") < root.stdout.index(b"noko.pdf.outline"), "outline follows text in the registry order")

# The other PDF commands still read the same file.
expect(run(["pdf", "info", E]), 0, "info on an outline file", out=b'{"schema":"noko.pdf.info/1","pageCount":3,"version":"1.7"}\n')

print(f"{checked} outline checks, {len(failures)} failures")
if failures:
    sys.exit(1)
print("ok")
