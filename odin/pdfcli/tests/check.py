"""Offline executable tests for `noko pdf` (design.md section 18.2).

Usage: python check.py ABSOLUTE_PATH_TO_NOKO

The real binary runs against synthetic PDFs assembled here from bytes with
computed cross-reference offsets (fixture builder F1). There is no network, no
provider, no credential, no real-world sample and no package install. The
parent environment carries canaries that must never matter. Standard library
only. Fixture builder F2 (CoreText through ctypes) is not implemented: if
PDFKit does not extract the Type0/ToUnicode Japanese fixture, the Japanese
assertions fail and the gap is reported, not hidden.
"""
import atexit
import hashlib
import json
import os
import re
import resource
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

if len(sys.argv) != 2 or not os.path.isabs(sys.argv[1]) or not os.access(sys.argv[1], os.X_OK):
    sys.exit("usage: check.py ABSOLUTE_PATH_TO_NOKO")
BIN = sys.argv[1]
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from odin_paths import build_dir
MARKER = "SYNTHETIC-PDF-MARKER"
BASE = ROOT / ".raven" / "noko-pdfcli"
BASE.mkdir(parents=True, exist_ok=True)
WORK = Path(tempfile.mkdtemp(prefix=f"check-{MARKER}-", dir=BASE))
FX = WORK / "fx"  # fixtures, read-only while the runs happen
CWD = WORK / "cwd"  # an empty working directory that must stay empty
FX.mkdir()
CWD.mkdir()
STARTED = time.monotonic()

# Children get an absolute private temporary directory under the Odin build
# root, resolved before any HOME override, never one at the home root. The
# canary HOME is a nonexistent subpath inside it.
TMP_ROOT = build_dir(ROOT)
RUN_TMP = tempfile.TemporaryDirectory(prefix="pdf-check-", dir=TMP_ROOT)
RUN_DIR = Path(RUN_TMP.name).resolve()
PARENT_ENV = {
    "PATH": "/usr/bin:/bin",
    "NOKO_PLUGIN_ID": "canary-plugin",
    "NOKO_PDF_PASSWORD": "canary-password",
    "ANTHROPIC_API_KEY": "CANARY-API-KEY-VALUE",
    "HOME": str(RUN_DIR / "no-such-home"),
    "TMPDIR": str(RUN_DIR),
    "TMP": str(RUN_DIR),
    "TEMP": str(RUN_DIR),
}
SHAPE = re.compile(r"\A(noko: (usage|error): [^\n]+\n|noko: try 'noko pdf --help'\n)*\Z")

failures = []
checked = 0


def cleanup():
    """Runs on every exit path (normal, sys.exit, exception): restores the
    permissions the fixtures removed, then deletes this run's work directory
    and private temporary directory. Only paths created by this run are touched."""
    s = globals().get("sock")
    if s is not None:
        s.close()
    for path, mode in ((FX, 0o755), (FX / "realdir", 0o755), (FX / "noread.pdf", 0o644)):
        try:
            os.chmod(path, mode)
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


# --- fixture builder F1 ----------------------------------------------------------------

def build_pdf(objects, header=b"%PDF-1.7\n", trailer=b""):
    """objects: {number: bytes body}. Writes a classic xref with real offsets."""
    out = bytearray(header)
    offsets = {}
    for num in sorted(objects):
        offsets[num] = len(out)
        out += b"%d 0 obj\n" % num + objects[num] + b"\nendobj\n"
    size = max(objects) + 1
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % size
    for num in range(1, size):
        out += b"%010d 00000 n \n" % offsets[num]
    out += b"trailer\n<< /Size %d /Root 1 0 R %s>>\nstartxref\n%d\n%%%%EOF\n" % (size, trailer, xref)
    return bytes(out)


def stream(data, extra=b""):
    return b"<< /Length %d %s>>\nstream\n" % (len(data), extra) + data + b"\nendstream"


TO_UNICODE = b"""/CIDInit /ProcSet findresource begin 12 dict begin begincmap
/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
/CMapName /Adobe-Identity-UCS def /CMapType 2 def
1 begincodespacerange <0000> <FFFF> endcodespacerange
3 beginbfchar <0001> <65E5> <0002> <672C> <0003> <8A9E> endbfchar
endcmap CMapName currentdict /CMap defineresource pop end end"""

PAGE_BOXES = b"/MediaBox [0 0 220 160] /CropBox [20 30 180 130]"
RESOURCES = b"/Resources << /Font << /F1 8 0 R /F2 9 0 R >> >>"


def page(num_content, rotate):
    rot = b" /Rotate %d" % rotate if rotate else b""
    body = b"<< /Type /Page /Parent 2 0 R " + PAGE_BOXES + rot
    if num_content:
        body += b" " + RESOURCES + b" /Contents %d 0 R" % num_content
    return body + b" >>"


def doc_objects():
    page1 = (b"BT /F1 12 Tf 30 110 Td (Noko 2026) Tj 0 -20 Td (Q\"q\"Q) Tj 0 -20 Td (B\\\\S) Tj "
             b"/F2 12 Tf 0 -20 Td <000100020003> Tj ET")
    page3 = b"BT /F1 12 Tf 30 80 Td (Three180Token) Tj ET"
    page4 = b"BT /F1 12 Tf 30 80 Td (" + MARKER.encode() + b") Tj ET"
    return {
        1: b"<< /Type /Catalog /Pages 2 0 R >>",
        2: b"<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R 6 0 R] /Count 4 >>",
        3: page(10, 0),
        4: page(0, 90),
        5: page(11, 180),
        6: page(12, 270),
        8: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        9: (b"<< /Type /Font /Subtype /Type0 /BaseFont /HeiseiMin-W3 /Encoding /Identity-H "
            b"/DescendantFonts [13 0 R] /ToUnicode 14 0 R >>"),
        10: stream(page1),
        11: stream(page3),
        12: stream(page4),
        13: (b"<< /Type /Font /Subtype /CIDFontType2 /BaseFont /HeiseiMin-W3 "
             b"/CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /DW 1000 "
             b"/FontDescriptor 15 0 R >>"),
        14: stream(TO_UNICODE),
        15: (b"<< /Type /FontDescriptor /FontName /HeiseiMin-W3 /Flags 4 /FontBBox [0 -200 1000 900] "
             b"/ItalicAngle 0 /Ascent 880 /Descent -120 /CapHeight 700 /StemV 80 >>"),
        7: b"<< >>",
    }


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


def encrypted_pdf(user_password):
    """Standard security handler V1 R2, RC4 40 bit, one encrypted content stream."""
    def pad(pw):
        return (pw + PAD)[:32]

    owner = b"owner-secret"
    okey = hashlib.md5(pad(owner)).digest()[:5]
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


def write(name, data):
    (FX / name).write_bytes(data)
    return str(FX / name)


def sparse(name, size):
    with open(FX / name, "wb") as f:
        f.write(b"%PDF-1.7\n")
        f.truncate(size)
    return str(FX / name)


DOC = write("doc.pdf", build_pdf(doc_objects()))
V14 = write("v14.pdf", build_pdf(doc_objects(), header=b"%PDF-1.4\n"))
LOCKED = write("locked.pdf", encrypted_pdf(b"user-secret"))
OPEN = write("open.pdf", encrypted_pdf(b""))
GARBAGE = write("garbage.pdf", b"%PDF-1.7\n" + bytes((65 + (k * 7) % 26) for k in range(400)))
NOHEADER = write("noheader.bin", b"this is not a pdf at all\n" * 20)
EMPTY = write("empty.pdf", b"")
BIG = sparse("big.pdf", 67108865)
with open(FX / "edge.pdf", "wb") as f:  # exactly the cap, all zero bytes
    f.truncate(67108864)
EDGE = str(FX / "edge.pdf")
MISSING = str(FX / "missing.pdf")
NOREAD = write("noread.pdf", build_pdf(doc_objects()))
os.chmod(NOREAD, 0)
(FX / "dir.pdf").mkdir()
os.mkfifo(FX / "fifo.pdf")
os.symlink(DOC, FX / "link.pdf")
(FX / "realdir").mkdir()
(FX / "realdir" / "inner.pdf").write_bytes((FX / "doc.pdf").read_bytes())
os.symlink(FX / "realdir", FX / "linkdir")
(FX / "-odd.pdf").write_bytes((FX / "doc.pdf").read_bytes())
sock = socket.socket(socket.AF_UNIX)
os.chdir(FX)
sock.bind("s.sock")  # short relative name: AF_UNIX paths are limited to 104 bytes
os.chdir(CWD)


def listing(path):
    out = {}
    for p in sorted(Path(path).rglob("*")):
        st = p.lstat()
        out[str(p.relative_to(path))] = (st.st_size, st.st_mtime_ns, stat.S_IMODE(st.st_mode))
    return out


os.chmod(FX / "realdir", 0o555)
os.chmod(FX, 0o555)
BEFORE = listing(FX)


# --- running ---------------------------------------------------------------------------

def run(args, *, env=None, timeout=60, cwd=None, close_stdout=False, close_stderr=False, max_fds=None, closed_fds=()):
    """Runs with stdin held open on a pipe; a run that waits is killed and reported.
    close_stdout / close_stderr give the child a pipe nobody reads, so every
    write to it fails (a broken pipe, not a signal death)."""
    dead = []
    def dead_pipe():
        pipe_r, pipe_w = os.pipe()
        os.close(pipe_r)
        dead.append(pipe_w)
        return pipe_w
    def prepare():
        # closed_fds really closes descriptors in the child (EBADF, not EPIPE).
        if max_fds:
            resource.setrlimit(resource.RLIMIT_NOFILE, (max_fds, max_fds))
        for fd in closed_fds:
            os.close(fd)
    proc = subprocess.Popen(
        [BIN, *args], stdin=subprocess.PIPE,
        stdout=dead_pipe() if close_stdout else subprocess.PIPE,
        stderr=dead_pipe() if close_stderr else subprocess.PIPE,
        env=env if env is not None else PARENT_ENV, cwd=cwd or CWD,
        preexec_fn=prepare if (max_fds or closed_fds) else None,
    )
    for fd in dead:
        os.close(fd)
    killed = []
    timer = threading.Timer(timeout, lambda: (killed.append(True), proc.kill()))
    timer.start()
    try:
        out = proc.stdout.read() if proc.stdout else b""
        err = proc.stderr.read() if proc.stderr else b""
        proc.wait()
    finally:
        timer.cancel()
        proc.stdin.close()
    result = subprocess.CompletedProcess([BIN, *args], proc.returncode, out, err)
    result.killed = bool(killed)
    return result


def expect(proc, code, *, what, out=None, err_has=None, names=()):
    check(not proc.killed, f"{what}: ran past its time limit")
    check(proc.returncode == code, f"{what}: exit {proc.returncode}, wanted {code}")
    if out is not None:
        check(proc.stdout == out, f"{what}: stdout {proc.stdout!r}, wanted {out!r}")
    err = proc.stderr.decode("utf-8", "replace")
    check(SHAPE.match(err) is not None, f"{what}: stderr has an unexpected shape")
    if err_has:
        check(err_has in err, f"{what}: stderr lacks {err_has!r}")
    for text in (MARKER, str(WORK), "/", *names):
        check(text not in err, f"{what}: stderr leaked {text!r}")
    if code == 0:
        check(err == "", f"{what}: stderr must be empty on success")
    else:
        check(proc.stdout == b"", f"{what}: stdout must be empty on failure")


# --- help --------------------------------------------------------------------------------

texts = []
for args in (["pdf", "--help"], ["pdf", "-h"], ["pdf", "info", "--help"], ["pdf", "text", "--help"],
             ["pdf", "pages", "-h", "--pages", "1"]):
    proc = run(args)
    expect(proc, 0, what=f"help {args}")
    check(proc.stdout.startswith(b"noko pdf:"), f"help {args}: text")
    texts.append(proc.stdout)
check(len(set(texts)) == 1, "one help text serves every pdf level")
for needle in (b"--pages", b"--max-text-bytes", b"1,3-5,8-", b"only once", b"64 MiB",
               b"10000", b"100000", b"encrypted", b"URLs", b"Standard"):
    check(needle in texts[0], f"pdf help mentions {needle!r}")

root = []
for args in (["--help"], ["-h"]):
    proc = run(args)
    expect(proc, 0, what=f"root help {args}")
    check(proc.stdout.startswith(b"noko: shipped operations"), f"root help {args}: starts with the index")
    for needle in (b"noko.pdf.info", b"noko.pdf.pages", b"noko.pdf.text", b"noko.pdf.outline", b"noko pdf --help", b"noko.ai.run"):
        check(needle in proc.stdout, f"root help {args}: lists {needle!r}")
    root.append(proc.stdout)
check(len(set(root)) == 1, "both root aliases are identical")
top = []
for args in (["ai", "--help"], ["ai", "run", "--help"]):
    proc = run(args)
    expect(proc, 0, what=f"narrow ai help {args}")
    check(proc.stdout.startswith(b"noko ai run:"), f"narrow ai help {args}: starts with the ai help")
    check(proc.stdout != root[0] and b"noko.pdf.info" not in proc.stdout, f"narrow ai help {args}: no root index")
    check(not proc.stdout.endswith(b"\nmore commands:\n  noko pdf --help    read-only local PDF inspection (info, pages, text)\n"),
          f"narrow ai help {args}: no discovery suffix")
    top.append(proc.stdout)
check(len(set(top)) == 1, "every narrow ai help level is identical")
proc = run(["--version"])
check(re.fullmatch(rb"noko \S+ \(odin\)\n", proc.stdout) is not None, "version line has no suffix")
expect(proc, 0, what="version")
proc = run([])  # delegated to aicli unchanged: its own diagnostic shape
check(proc.returncode == 2 and proc.stdout == b"" and b"unknown command" in proc.stderr, "noko without arguments")

# --- info, pages, text ------------------------------------------------------------------

expect(run(["pdf", "info", DOC]), 0, what="info", out=b'{"schema":"noko.pdf.info/1","pageCount":4,"version":"1.7"}\n')
expect(run(["pdf", "info", V14]), 0, what="info 1.4", out=b'{"schema":"noko.pdf.info/1","pageCount":4,"version":"1.4"}\n')

ALL_PAGES = (b'{"schema":"noko.pdf.pages/1","pageCount":4,"selected":4,"pages":['
             b'{"page":1,"width":160,"height":100,"rotation":0},{"page":2,"width":100,"height":160,"rotation":90},'
             b'{"page":3,"width":160,"height":100,"rotation":180},{"page":4,"width":100,"height":160,"rotation":270}]}\n')
expect(run(["pdf", "pages", DOC]), 0, what="pages", out=ALL_PAGES)
proc = run(["pdf", "pages", "--pages", "3,1", DOC])
expect(proc, 0, what="pages 3,1")
data = json.loads(proc.stdout, object_pairs_hook=lambda pairs: pairs)
check([k for k, _ in data] == ["schema", "pageCount", "selected", "pages"], "pages key order")
pages = json.loads(proc.stdout)["pages"]
check([p["page"] for p in pages] == [3, 1], "pages in the order written")
check(all(list(p) == ["page", "width", "height", "rotation"] for p in pages), "page key order")
proc = run(["pdf", "pages", "--pages", "2-", DOC])
expect(proc, 0, what="pages 2-")
check([p["page"] for p in json.loads(proc.stdout)["pages"]] == [2, 3, 4], "open range")
proc = run(["pdf", "pages", "--pages=4", DOC])
expect(proc, 0, what="pages =4")
check(json.loads(proc.stdout)["pages"] == [{"page": 4, "width": 100, "height": 160, "rotation": 270}], "page 4")

proc = run(["pdf", "text", DOC])
expect(proc, 0, what="text")
raw = proc.stdout
check(raw.endswith(b"\n") and raw.count(b"\n") == 1, "text stdout is one line")
text = json.loads(raw.decode("utf-8"))
check(list(text) == ["schema", "pageCount", "selected", "maxTextBytes", "textBytes", "truncated", "pages"], "text key order")
check(text["schema"] == "noko.pdf.text/1" and text["pageCount"] == 4 and text["selected"] == 4, "text header")
check(text["maxTextBytes"] == 1048576 and text["truncated"] is False, "text budget fields")
pt = text["pages"]
check(len(pt) == 4, "four text pages")
if len(pt) == 4:
    p1 = pt[0]["text"]
    check("Noko 2026" in p1, "page 1 Latin text")
    check('Q"q"Q' in p1, "page 1 quoted token")
    check("B\\S" in p1, "page 1 backslash token")
    check("日本語" in p1, "page 1 Japanese text (fixture assumption A5)")
    check(pt[1] == {"page": 2, "bytes": 0, "truncated": False, "text": ""}, "page 2 is blank")
    check("Three180Token" in pt[2]["text"], "page 3 rotated 180")
    check(MARKER in pt[3]["text"], "page 4 rotated 270")
    check(all(p["bytes"] == len(p["text"].encode("utf-8")) for p in pt), "bytes is the UTF-8 length")
    check(text["textBytes"] == sum(p["bytes"] for p in pt), "textBytes is the sum")
    check(raw.count(MARKER.encode()) == 1, "the marker appears only in page 4's text")
    check("日本語".encode() in raw and b"\\u65e5" not in raw, "Japanese is raw UTF-8")

# Truncation: whole scalars only, within the budget, later pages omitted.
for budget in (4, 1):
    proc = run(["pdf", "text", "--max-text-bytes", str(budget), DOC])
    expect(proc, 0, what=f"text budget {budget}")
    cut = json.loads(proc.stdout.decode("utf-8"))
    check(cut["truncated"] is True and len(cut["pages"]) == 1, f"budget {budget}: cut after the first page")
    check(cut["textBytes"] <= budget and cut["maxTextBytes"] == budget, f"budget {budget}: within the budget")
    check(cut["pages"][0]["truncated"] is True, f"budget {budget}: the cut page says so")
    check(len(cut["pages"][0]["text"].encode("utf-8")) == cut["pages"][0]["bytes"] <= budget, f"budget {budget}: bytes")
expect(run(["pdf", "text", "--max-text-bytes", "16777216", DOC]), 0, what="max budget accepted")
for bad in ("16777217", "0", "01", "1k", "-1", "", "123456789"):
    expect(run(["pdf", "text", "--max-text-bytes", bad, MISSING]), 2, what=f"budget {bad!r}")

# --- argv refusals happen before any I/O (a missing file would give exit 7) --------------

many = ",".join(str(2 * k + 1) for k in range(33))
for spec in ("0", "01", "1,,2", "1-2-3", " 1", "3-1", "1000000", "100001", many, "2,2", "1-3,3", "5-,7", "", "+1", "1..3"):
    expect(run(["pdf", "pages", "--pages", spec, MISSING]), 2, what=f"pages {spec[:20]!r}")
expect(run(["pdf", "pages", "--pages", "5", DOC]), 2, what="page past the end", err_has="beyond the last page")
expect(run(["pdf", "pages", "--pages", "4-9", DOC]), 2, what="range past the end", err_has="beyond the last page")
expect(run(["pdf", "pages", "--pages", "5-,3", DOC]), 2, what="open range past the end")

refusals = [
    ["pdf"], ["pdf", "merge", "a", "b"], ["pdf", "info"], ["pdf", "info", "a", "b"], ["pdf", "info", ""],
    ["pdf", "info", "-"], ["pdf", "info", "https://example.invalid/a.pdf"], ["pdf", "info", "file:///tmp/a.pdf"],
    ["pdf", "info", "a" * 1024], ["pdf", "info", "a", "--", "b"],
    ["pdf", "info", "--output", "x", MISSING], ["pdf", "info", "--output-dir", "x", MISSING],
    ["pdf", "info", "--in-place", MISSING], ["pdf", "info", "--force", MISSING],
    ["pdf", "info", "--password-file", "x", MISSING], ["pdf", "info", "--password-stdin", MISSING],
    ["pdf", "info", "--repair", MISSING], ["pdf", "info", "--remote=prod", MISSING],
    ["pdf", "info", "--all-remotes", MISSING], ["pdf", "info", "--pretty", MISSING],
    ["pdf", "info", "--version", MISSING], ["pdf", "--version"], ["pdf", "info", "--pages", "1", MISSING],
    ["pdf", "pages", "--pages", "-1", MISSING], ["pdf", "pages", "--pages", "1", "--pages", "2", MISSING],
    ["pdf", "text", "--output", "x", MISSING], ["pdf", "decrypt", MISSING], ["pdf", "rotate", MISSING],
]
for args in refusals:
    expect(run(args), 2, what=f"refusal {[a[:24] for a in args]}")
expect(run(["pdf", "info", "--bogus"]), 2, what="argument number", err_has="(argument 3)")
expect(run(["pdf", "--bogus"]), 2, what="top argument number", err_has="(argument 2)")
expect(run(["pdf", "info", "a", "b"]), 2, what="stray positional", err_has="(argument 4)")

# --- file refusals -------------------------------------------------------------------

started = time.monotonic()
expect(run(["pdf", "info", MISSING]), 7, what="missing file", names=("missing.pdf",))
if os.geteuid() != 0:
    expect(run(["pdf", "info", NOREAD]), 7, what="mode 000 file", names=("noread.pdf",))
expect(run(["pdf", "info", "s.sock"], cwd=FX), 7, what="unix socket")
expect(run(["pdf", "info", str(FX / "dir.pdf")]), 3, what="directory", names=("dir.pdf",))
expect(run(["pdf", "info", str(FX / "fifo.pdf")], timeout=5), 3, what="fifo without a writer", names=("fifo.pdf",))
check(time.monotonic() - started < 30, "fifo and refusals returned promptly")
expect(run(["pdf", "info", "/dev/null"]), 3, what="/dev/null")
expect(run(["pdf", "info", str(FX / "link.pdf")]), 3, what="symlink leaf", names=("link.pdf",))
expect(run(["pdf", "info", str(FX / "linkdir" / "inner.pdf")]), 0, what="symlinked parent directory",
       out=b'{"schema":"noko.pdf.info/1","pageCount":4,"version":"1.7"}\n')
expect(run(["pdf", "info", "--", "-odd.pdf"], cwd=FX), 0, what="name starting with a dash after --",
       out=b'{"schema":"noko.pdf.info/1","pageCount":4,"version":"1.7"}\n')
expect(run(["pdf", "info", EMPTY]), 4, what="empty file", names=("empty.pdf",))
expect(run(["pdf", "info", BIG]), 5, what="oversized file", names=("big.pdf",))
for name, path in (("edge", EDGE), ("noheader", NOHEADER), ("garbage", GARBAGE)):
    expect(run(["pdf", "info", path]), 4, what=f"invalid {name}")
for cmd in ("info", "pages", "text"):
    for name, path in (("locked", LOCKED), ("open", OPEN)):
        expect(run(["pdf", cmd, path]), 6, what=f"encrypted {name} {cmd}", out=b"", err_has="encrypted documents are not supported")

# --- read-only, closed stdout, environment ------------------------------------------------

check(listing(FX) == BEFORE, "the fixture directory is unchanged (names, sizes, modification times)")
check(list(CWD.iterdir()) == [], "no file appeared in the working directory")
for args in (["pdf", "--help"], ["pdf", "info", DOC]):
    proc = run(args, close_stdout=True)
    check(proc.returncode == 1, f"closed stdout {args[1]}: exit {proc.returncode} (a negative value is a signal death)")
    check(b"writing the result failed" in proc.stderr, f"closed stdout {args[1]}: reported on stderr")
# A closed stderr is never replaced by a temporary descriptor: the exit code still
# tells the story and nothing dies of a signal.
for args, code in ((["pdf", "info", MISSING], 7), (["pdf", "info", "-"], 2), (["pdf", "--bogus"], 2)):
    proc = run(args, close_stderr=True)
    check(proc.returncode == code, f"closed stderr {args[1]}: exit {proc.returncode}, wanted {code}")
    check(proc.stdout == b"", f"closed stderr {args[1]}: stdout stays empty")
proc = run(["pdf", "text", DOC], close_stderr=True)
check(proc.returncode == 0 and proc.stdout.endswith(b"\n"), "closed stderr does not disturb a successful text run")
# With only one descriptor to spare the stderr guard cannot be set up. The run must
# then refuse the native call (fail closed) instead of letting CoreGraphics write to
# stderr: whatever the exit code, stderr keeps the fixed shape and stdout stays empty.
for name, path in (("garbage.pdf", GARBAGE), ("doc.pdf", DOC)):
    proc = run(["pdf", "info", str(path)], env={**PARENT_ENV, "CG_PDF_VERBOSE": "1"}, max_fds=4)
    check(not proc.killed and proc.returncode >= 0, f"low descriptors {name}: no signal death")
    check(proc.stdout == b"" or proc.returncode == 0, f"low descriptors {name}: no stdout on failure")
    err = proc.stderr.decode("utf-8", "replace")
    check(SHAPE.match(err) is not None, f"low descriptors {name}: stderr has the fixed shape")
    check("CoreGraphics" not in err and "CGPDF" not in err, f"low descriptors {name}: no native text on stderr")
# Really closed descriptors (EBADF): every subset of {0, 1, 2}, native logging on
# and off, a failing (garbage) and a succeeding document. stderr must never carry
# native text; descriptors that were closed must stay closed (no stray output).
for closed in ((), (0,), (1,), (2,), (0, 1), (0, 2), (1, 2), (0, 1, 2)):
    for name, path, want in (("garbage.pdf", GARBAGE, 4), ("doc.pdf", DOC, 0)):
        for verbose in (False, True):
            env = {**PARENT_ENV, **({"CG_PDF_VERBOSE": "1"} if verbose else {})}
            proc = run(["pdf", "info", str(path)], env=env, closed_fds=closed)
            tag = f"closed fds {closed} {name} verbose={verbose}"
            check(not proc.killed and proc.returncode >= 0, f"{tag}: no signal death")
            expected = 1 if (1 in closed and want == 0) else want
            check(proc.returncode == expected, f"{tag}: exit {proc.returncode}, wanted {expected}")
            err = proc.stderr.decode("utf-8", "replace")
            check(SHAPE.match(err) is not None, f"{tag}: stderr has the fixed shape")
            check("CoreGraphics" not in err and "CGPDF" not in err and "xref" not in err, f"{tag}: no native text on stderr")
            check((proc.stdout != b"") == (want == 0 and 1 not in closed), f"{tag}: stdout only on success")
proc = run(["pdf", "info", DOC], env={})
expect(proc, 0, what="empty environment", out=b'{"schema":"noko.pdf.info/1","pageCount":4,"version":"1.7"}\n')

# --- outline: its own fixtures and expectations, same binary ------------------------------------

outline_run = subprocess.run([sys.executable, "-B", str(HERE / "outline_check.py"), BIN],
                             capture_output=True, text=True, timeout=900)
sys.stdout.write(outline_run.stdout)
sys.stderr.write(outline_run.stderr)
check(outline_run.returncode == 0, "outline_check.py passes")

# --- done -------------------------------------------------------------------------------------

elapsed = time.monotonic() - STARTED
print(f"{checked} checks, {len(failures)} failures, {elapsed:.1f}s, work directory {WORK.name}")
if failures:
    sys.exit(1)
print("ok")
