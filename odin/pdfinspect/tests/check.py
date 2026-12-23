"""Real CLI checks for the bounded PDF inspection verbs.

Usage: python -B check.py ABSOLUTE_PATH_TO_NOKO

Every fixture is a tiny synthetic PDF written below a private directory that
is created under TMPDIR. Expected rows are computed here from the fixture
specification, never read back from the program. No network, no user data.
"""
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pdfgen  # noqa: E402
from pdfgen import build, hex_string, literal  # noqa: E402

if len(sys.argv) != 2 or not os.path.isabs(sys.argv[1]):
    sys.exit("usage: check.py ABSOLUTE_PATH_TO_NOKO")
NOKO = sys.argv[1]
FAILED = []

BASE = Path(os.path.realpath(tempfile.mkdtemp(prefix="pdfinspect-check.")))
FIX = BASE / "fixtures"
FIX.mkdir()
COUNTER = [0]


def check(cond, what):
    if not cond:
        FAILED.append(what)
        print("FAIL:", what)


def run(*args, cwd=None, close_stdout=False):
    if close_stdout:
        # Exec with standard output closed: the late reporting failure.
        script = 'exec "$0" "$@" >&-'
        return subprocess.run(["/bin/sh", "-c", script, NOKO, *args], capture_output=True, timeout=300, cwd=cwd)
    return subprocess.run([NOKO, *args], capture_output=True, timeout=300, cwd=cwd)


def grant():
    """A fresh empty 0700 grant directory."""
    COUNTER[0] += 1
    path = BASE / f"grant{COUNTER[0]}"
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def fixture(name, data):
    path = FIX / name
    path.write_bytes(data)
    return path


def js(obj):
    return (json.dumps(obj, separators=(",", ":"), ensure_ascii=False) + "\n").encode()


def expect(proc, code, what, out=None, err_has=None):
    check(proc.returncode == code, f"{what}: exit {proc.returncode} (want {code}) stderr={proc.stderr!r}")
    if code == 0:
        check(proc.stderr == b"", f"{what}: empty stderr on success")
    else:
        check(proc.stdout == b"", f"{what}: empty stdout on failure")
        check(proc.stderr.endswith(b"\n") and proc.stderr.count(b"\n") <= 2, f"{what}: short diagnostic")
        check(str(BASE).encode() not in proc.stderr and b"fixtures" not in proc.stderr,
              f"{what}: diagnostic names no path")
    if out is not None:
        check(proc.stdout == out, f"{what}: stdout {proc.stdout!r} != {out!r}")
    if err_has is not None:
        check(err_has in proc.stderr, f"{what}: stderr has {err_has!r}: {proc.stderr!r}")


def listing(root):
    return sorted(p.name for p in Path(root).iterdir())


# --- fixtures --------------------------------------------------------------------------------

GRAY = bytes([10, 20, 30, 40])
RGB = bytes(range(1, 13))  # 2 by 2 RGB
BIG = bytes((i * 7 + i // 13) & 255 for i in range(200_000))
NASTY = b"line one\nendstream\nendobj\n\x00\x01\x02 stream\r\n%%EOF\nstartxref\n0\n"

IMAGES = [
    {"w": 2, "h": 2, "cs": "gray", "data": GRAY, "flate": False},
    {"w": 2, "h": 2, "cs": "rgb", "data": RGB, "flate": True},
]
USES = [[(b"Im2", 1), (b"Im1", 0)], [(b"Im1", 0)]]

minimal, _ = build()
two_pages, _ = build(pages=2)
fixture("minimal.pdf", minimal)
fixture("two.pdf", two_pages)
fixture("-dash.pdf", minimal)

images_pdf, images_meta = build(pages=2, images=IMAGES, uses=USES)
fixture("images.pdf", images_pdf)

ATTS = [
    {"key": literal("a-key"), "f": literal("plain.txt"), "data": b"hello", "flate": False,
     "expect": "plain.txt", "subtype": b"text#2Fplain", "expect_subtype": "text/plain"},
    {"key": literal("b-key"), "f": literal("old.txt"), "uf": hex_string("日本語 \U0001f600.txt"),
     "data": BIG, "flate": True, "expect": "日本語 \U0001f600.txt"},
    {"key": literal("c-key"), "f": literal("../../etc/passwd"), "data": NASTY, "expect": "../../etc/passwd"},
    {"key": literal("d-key"), "f": literal('q"uo\\te.txt'), "data": b"", "expect": 'q"uo\\te.txt', "size": False},
    {"key": literal("e-key"), "data": b"by key", "expect": "e-key"},
    {"key": literal("f-key"), "f": literal("plain.txt"), "data": b"duplicate name", "expect": "plain.txt"},
]
ANNOT = [[{"f": literal("note.bin"), "data": bytes(range(256)), "flate": True, "expect": "note.bin"}], []]
atts_pdf, atts_meta = build(pages=2, tree=ATTS, nested=True, annot_files=ANNOT, links=[[1], [0]],
                            images=IMAGES[:1], uses=[[(b"Im1", 0)], []])
fixture("atts.pdf", atts_pdf)


def att_rows(meta):
    rows = []
    for k, a in enumerate(meta["attachments"]):
        rows.append({"index": k, "source": a["source"], "name": a["name"], "subtype": a["subtype"],
                     "filters": ["FlateDecode"] if a["flate"] else [], "encodedBytes": a["encoded"],
                     "decodedBytes": len(a["data"])})
    return rows


def image_rows(meta, pages):
    rows = []
    for page, name, idx in sorted(meta["page_rows"], key=lambda r: (r[0], r[1])):
        spec = meta["images"][idx]["spec"]
        rows.append({"index": len(rows), "page": page,
                     "objectId": {"number": meta["image_ids"][idx], "generation": 0},
                     "width": spec["w"], "height": spec["h"], "bitsPerComponent": 8,
                     "colorSpace": "DeviceGray" if spec["cs"] == "gray" else "DeviceRGB",
                     "filters": ["FlateDecode"] if spec.get("flate") else [],
                     "encodedBytes": meta["images"][idx]["stored"], "decodedBytes": len(spec["data"])})
    return rows


# --- usage, help and argument errors ------------------------------------------------------------

root_help = run("pdf", "--help")
expect(root_help, 0, "pdf --help")
for verb in ("validate", "attachments", "images", "extract-attachments", "extract-images"):
    check(f"noko pdf {verb}".encode() in root_help.stdout, f"help lists {verb}")
    h = run("pdf", verb, "--help")
    expect(h, 0, f"{verb} --help", out=root_help.stdout)
check(run("pdf", "info", "--help").stdout == root_help.stdout, "one help text serves every pdf level")
expect(run("pdf", "images", "-h"), 0, "images -h", out=root_help.stdout)

M = str(FIX / "minimal.pdf")
G0 = grant()
usage_cases = [
    (["validate"], "validate without file"),
    (["validate", M, M], "validate with two files"),
    (["validate", "--bogus", M], "unknown option"),
    (["validate", M, "--bogus"], "misplaced unknown option"),
    (["validate", "--output-dir", str(G0), M], "validate refuses --output-dir"),
    (["attachments", "--pages", "1", M], "attachments refuses --pages"),
    (["validate", "-"], "stdin"),
    (["validate", "https://example.invalid/a.pdf"], "url"),
    (["validate", ""], "empty name"),
    (["extract-images", M], "extract without grant"),
    (["extract-images", "--output-dir"], "extract grant without value"),
    (["extract-images", "--output-dir", str(G0), "--output-dir", str(G0), M], "repeated grant"),
    (["extract-images", M, "--output-dir", str(G0)], "misplaced grant"),
    (["extract-attachments", "--output-dir", "", M], "empty grant"),
    (["extract-attachments", "--force", "--output-dir", str(G0), M], "force"),
    (["extract-attachments", "--password", "x", "--output-dir", str(G0), M], "password"),
    (["extract-attachments", "--repair", "--output-dir", str(G0), M], "repair"),
]
for args, what in usage_cases:
    expect(run("pdf", *args), 2, what)
check(listing(G0) == [], "usage errors write nothing")
expect(run("pdf", "validate", "--", "-dash.pdf", cwd=FIX), 0, "literal dash name",
       out=js({"schema": "noko.pdf.validate/1", "valid": True, "findings": [], "pageCount": 1}))
expect(run("pdf", "validate", "--", "-dash.pdf", "-dash.pdf", cwd=FIX), 2, "two operands after --")

# --- read verbs -----------------------------------------------------------------------------------

expect(run("pdf", "validate", M), 0, "validate minimal",
       out=js({"schema": "noko.pdf.validate/1", "valid": True, "findings": [], "pageCount": 1}))
expect(run("pdf", "validate", str(FIX / "two.pdf")), 0, "validate two pages",
       out=js({"schema": "noko.pdf.validate/1", "valid": True, "findings": [], "pageCount": 2}))
expect(run("pdf", "attachments", M), 0, "empty attachments",
       out=js({"schema": "noko.pdf.attachments/1", "attachments": []}))
expect(run("pdf", "images", M), 0, "empty images", out=js({"schema": "noko.pdf.images/1", "images": []}))

exp_images = image_rows(images_meta, 2)
expect(run("pdf", "images", str(FIX / "images.pdf")), 0, "images in page then name order",
       out=js({"schema": "noko.pdf.images/1", "images": exp_images}))
check([r["page"] for r in exp_images] == [1, 1, 2] and exp_images[0]["colorSpace"] == "DeviceGray",
      "fixture shares one image between two pages and sorts resource names")
check(exp_images[0]["objectId"] == exp_images[2]["objectId"], "shared image keeps one object id")

exp_atts = att_rows(atts_meta)
expect(run("pdf", "attachments", str(FIX / "atts.pdf")), 0, "attachments in tree then annotation order",
       out=js({"schema": "noko.pdf.attachments/1", "attachments": exp_atts}))
check([r["source"] for r in exp_atts] == ["tree"] * 6 + ["annotation"], "tree rows precede annotation rows")
expect(run("pdf", "validate", str(FIX / "atts.pdf")), 0, "validate with links, images and attachments",
       out=js({"schema": "noko.pdf.validate/1", "valid": True, "findings": [], "pageCount": 2}))

# --- extraction -------------------------------------------------------------------------------------


def files_of(root, sub):
    return sorted(p.name for p in (Path(root) / sub).iterdir())


# Empty inventories succeed and create no directory.
for verb, schema in (("extract-attachments", "noko.pdf.extract-attachments/1"),
                     ("extract-images", "noko.pdf.extract-images/1")):
    g = grant()
    expect(run("pdf", verb, "--output-dir", str(g), M), 0, f"{verb} empty",
           out=js({"schema": schema, "files": []}))
    check(listing(g) == [], f"{verb} empty creates nothing")

g = grant()
proc = run("pdf", "extract-images", "--output-dir", str(g), str(FIX / "images.pdf"))
exp_files = [{"sourceIndex": k, "path": f"images/image-{k:04d}.bin", "bytes": r["decodedBytes"], "image": r}
             for k, r in enumerate(exp_images)]
expect(proc, 0, "extract-images", out=js({"schema": "noko.pdf.extract-images/1", "files": exp_files}))
check(listing(g) == ["images"], "only the new directory is published")
check(files_of(g, "images") == [f"image-{k:04d}.bin" for k in range(3)], "image leaves are generated")
order_expect = [GRAY if r["colorSpace"] == "DeviceGray" else RGB for r in exp_images]
for k, data in enumerate(order_expect):
    path = g / "images" / f"image-{k:04d}.bin"
    check(path.read_bytes() == data, f"image {k} bytes equal the raw samples")
    check(stat.S_IMODE(path.stat().st_mode) == 0o600 and path.stat().st_nlink == 1, f"image {k} mode 0600")
check(stat.S_IMODE((g / "images").stat().st_mode) == 0o700, "published directory is private")

g = grant()
proc = run("pdf", "extract-attachments", "--output-dir", str(g), str(FIX / "atts.pdf"))
exp_files = [{"sourceIndex": k, "path": f"attachments/attachment-{k:04d}.bin", "bytes": len(a["data"])}
             for k, a in enumerate(atts_meta["attachments"])]
expect(proc, 0, "extract-attachments", out=js({"schema": "noko.pdf.extract-attachments/1", "files": exp_files}))
check(listing(g) == ["attachments"], "only the new directory is published (attachments)")
check(files_of(g, "attachments") == [f"attachment-{k:04d}.bin" for k in range(7)], "attachment leaves are generated")
for k, a in enumerate(atts_meta["attachments"]):
    path = g / "attachments" / f"attachment-{k:04d}.bin"
    check(path.read_bytes() == a["data"], f"attachment {k} bytes equal the payload")
    check(stat.S_IMODE(path.stat().st_mode) == 0o600, f"attachment {k} mode 0600")
check(not (BASE.parent / "etc").exists() and not (g.parent / "etc").exists(), "traversal label stayed a label")

# --- refusals: damaged, unsupported and limit cases ------------------------------------------------------


def refuse(name, data, code, finding=None, verbs=("validate", "attachments", "images")):
    path = fixture(name + ".pdf", data)
    for verb in verbs:
        err = finding.encode() if finding else None
        expect(run("pdf", verb, str(path)), code, f"{name} {verb}", err_has=err)
    for verb in ("extract-attachments", "extract-images"):
        g2 = grant()
        err = finding.encode() if finding else None
        expect(run("pdf", verb, "--output-dir", str(g2), str(path)), code, f"{name} {verb}", err_has=err)
        check(listing(g2) == [], f"{name} {verb} publishes nothing")


def mutate(data, old, new, count=1):
    assert old in data, old
    return data.replace(old, new, count)


xref_at = minimal.rindex(b"xref\n0 ")
refuse("truncated-xref", minimal[:xref_at + 40], 4, "damaged")
refuse("truncated-tail", minimal[:-6], 4, "tail")
refuse("empty-document", b"%PDF-1.7\n", 4)
refuse("not-pdf", b"hello world, this is not a pdf at all, only text, sixty bytes long....\n", 4)
drift, _ = build(shift={3: 1})
refuse("xref-drift", drift, 4, "object-gap")
drift_back, _ = build(shift={3: -1})
refuse("xref-drift-back", drift_back, 4)
generation, _ = build(gens={3: 1})
refuse("wrong-generation", generation, 4, "object-header")
cycle = mutate(minimal, b"/Kids [3 0 R]", b"/Kids [2 0 R]")
refuse("page-cycle", cycle, 4)
count_off = mutate(minimal, b"/Count 1", b"/Count 2")
refuse("wrong-count", count_off, 4, "page-count")
length_off, _ = build(content=b"q Q")
refuse("wrong-length", mutate(length_off, b"/Length 3", b"/Length 4"), 4, "stream-length")
bad_name, _ = build(tree=[{"key": literal("k"), "f": b"<FEFFD83D>", "data": b"x", "expect": "x"}])
refuse("lone-surrogate", bad_name, 4, "text-string")
encrypted, _ = build(trailer=b"/Encrypt << /Filter /Standard /V 1 /R 2 >>")
refuse("encrypted", encrypted, 6, "encrypted")
remote_link, _ = build(raw_annots={0: [b"<< /Type /Annot /Subtype /Link /Rect [0 0 1 1] /A << /S /URI /URI (http://example.invalid/) >> >>"]})
refuse("remote-action", remote_link, 4, "unsupported-action")
launch, _ = build(extra_catalog=b" /OpenAction << /S /Launch /F (x) >>")
refuse("open-action", launch, 4, "unsupported-action")
dct, _ = build(images=[{"w": 2, "h": 2, "cs": "gray", "data": GRAY, "extra": b" /Filter /DCTDecode"}],
               uses=[[(b"Im1", 0)]])
refuse("dct-filter", dct, 4, "unsupported-filter")
lzw, _ = build(content_extra=b"/Filter /LZWDecode")
refuse("lzw-filter", lzw, 4, "unsupported-filter")
predictor, _ = build(content_extra=b"/Filter /FlateDecode /DecodeParms << /Predictor 12 >>")
refuse("predictor", predictor, 4, "unsupported-filter")
masked, _ = build(images=[{"w": 2, "h": 2, "cs": "gray", "data": GRAY, "extra": b" /ImageMask true"}],
                  uses=[[(b"Im1", 0)]])
refuse("image-mask", masked, 4, "unsupported-image")
short, _ = build(images=[{"w": 2, "h": 2, "cs": "gray", "data": b"\x01\x02\x03", "bad_length": True}],
                 uses=[[(b"Im1", 0)]])
refuse("image-length", short, 4, "image-length")
cut_data = zlib.compress(b"payload bytes here, long enough to need real deflate data", 6)[:-3]
cut, _ = build(tree=[{"key": literal("k"), "f": literal("a"), "data": b"x", "flate": True,
                      "stored": cut_data, "size": False, "expect": "a"}])
refuse("truncated-flate", cut, 4, "flate-data")
size_lie, _ = build(tree=[{"key": literal("k"), "f": literal("a"), "data": b"abc", "expect": "a"}])
refuse("embedded-size", mutate(size_lie, b"/Size 3", b"/Size 4"), 4, "embedded-size")
no_name, _ = build(annot_files=[[{"data": b"x", "expect": "?"}]])
refuse("annotation-without-name", no_name, 4, "filespec")
remote_file, _ = build(tree=[{"key": literal("k"), "f": literal("a"), "data": b"x", "expect": "a",
                              "spec_extra": b" /FS /URL"}])
refuse("remote-file", remote_file, 4, "unsupported-action")
revision = mutate(minimal, b"/Root 1 0 R", b"/Root 1 0 R /Prev 5")
refuse("trailing-revision", revision, 4, "revision")
d = pdfgen.Doc()
cat, root, page, content = d.new(), d.new(), d.new(), d.new()
d.obj(cat, b"<< /Type /Catalog /Pages 2 0 R >>")
d.obj(root, b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>")
d.obj(page, b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 10 10] /Contents 4 0 R >>")
d.stream(content, b"", b"q Q")
d.buf += b"9 0 obj\n<< /Unlisted true >>\nendobj\n"  # present in the file, absent from the xref
refuse("unlisted-object", d.finish(), 4, "object-gap")

# Limits. Each case is individually legal in form and only the counters refuse it.
bomb = zlib.compress(b"\0" * (8 * 1024 * 1024 + 1), 9)
d = pdfgen.Doc()
cat, root, page, content = d.new(), d.new(), d.new(), d.new()
d.obj(cat, b"<< /Type /Catalog /Pages 2 0 R >>")
d.obj(root, b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>")
d.obj(page, b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 10 10] /Contents 4 0 R >>")
d.stream(content, b"/Filter /FlateDecode", bomb)
refuse("flate-expansion", d.finish(), 5, "stream")
exact = zlib.compress(b"\0" * (8 * 1024 * 1024), 9)
d = pdfgen.Doc()
cat, root, page, content = d.new(), d.new(), d.new(), d.new()
d.obj(cat, b"<< /Type /Catalog /Pages 2 0 R >>")
d.obj(root, b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>")
d.obj(page, b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 10 10] /Contents 4 0 R >>")
d.stream(content, b"/Filter /FlateDecode", exact)
exact_pdf = d.finish()
fixture("exact-stream.pdf", exact_pdf)
expect(run("pdf", "validate", str(FIX / "exact-stream.pdf")), 0, "a stream of exactly 8 MiB is admitted",
       out=js({"schema": "noko.pdf.validate/1", "valid": True, "findings": [], "pageCount": 1}))

# Five legal 8 MiB streams exceed the 32 MiB total of encoded plus decoded charges.
d = pdfgen.Doc()
cat, root, page, content = d.new(), d.new(), d.new(), d.new()
d.obj(cat, b"<< /Type /Catalog /Pages 2 0 R >>")
d.obj(root, b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>")
d.obj(page, b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 10 10] /Contents 4 0 R >>")
d.stream(content, b"/Filter /FlateDecode", exact)
for _ in range(4):
    d.stream(d.new(), b"/Filter /FlateDecode", exact)
refuse("many-streams-over-total", d.finish(), 5, "charge")

# Depth: a chain of 40 intermediate page tree nodes.
d = pdfgen.Doc()
cat = d.new()
nodes = [d.new() for _ in range(41)]
leaf = d.new()
cont = d.new()
d.obj(cat, b"<< /Type /Catalog /Pages %d 0 R >>" % nodes[0])
for i, n in enumerate(nodes):
    parent = b"" if i == 0 else b" /Parent %d 0 R" % nodes[i - 1]
    child = nodes[i + 1] if i + 1 < len(nodes) else leaf
    d.obj(n, b"<< /Type /Pages" + parent + b" /Kids [%d 0 R] /Count 1 >>" % child)
d.obj(leaf, b"<< /Type /Page /Parent %d 0 R /MediaBox [0 0 10 10] /Contents %d 0 R >>" % (nodes[-1], cont))
d.stream(cont, b"", b"q Q")
refuse("deep-tree", d.finish(), 5, "depth")

too_many_slots, _ = build(size=16_385)
refuse("too-many-slots", too_many_slots, 5, "xref-slots")
at_slots, _ = build(size=16_384)
fixture("slots.pdf", at_slots)
expect(run("pdf", "validate", str(FIX / "slots.pdf")), 0, "16384 slots are admitted",
       out=js({"schema": "noko.pdf.validate/1", "valid": True, "findings": [], "pageCount": 1}))

many = [{"key": literal("k%03d" % i), "f": literal("f%03d" % i), "data": b"x", "expect": "f%03d" % i}
        for i in range(257)]
over, _ = build(tree=many)
refuse("too-many-files", over, 5, "inventory")
at = [{**e} for e in many[:256]]
at_pdf, at_meta = build(tree=at)
fixture("files256.pdf", at_pdf)
expect(run("pdf", "attachments", str(FIX / "files256.pdf")), 0, "256 files are admitted",
       out=js({"schema": "noko.pdf.attachments/1", "attachments": att_rows(at_meta)}))
g = grant()
expect(run("pdf", "extract-attachments", "--output-dir", str(g), str(FIX / "files256.pdf")), 0, "256 files extract")
check(len(files_of(g, "attachments")) == 256, "256 files published together")

# One 8 MiB attachment is legal and is published whole. Three of them exceed the
# charge total, because every stream is charged when it is checked, again for
# each use and again when it is decoded for publication. The 16 MiB published
# payload cap sits behind that total and is covered by the package tests.
one_big = [{"key": literal("k0"), "f": literal("big0"), "data": b"\x07" * (8 * 1024 * 1024),
            "flate": True, "expect": "big0"}]
one_pdf, _ = build(tree=one_big)
fixture("one-big.pdf", one_pdf)
g = grant()
expect(run("pdf", "extract-attachments", "--output-dir", str(g), str(FIX / "one-big.pdf")), 0, "8 MiB attachment extracts")
check((g / "attachments" / "attachment-0000.bin").read_bytes() == b"\x07" * (8 * 1024 * 1024),
      "8 MiB attachment is byte exact")
three = [{"key": literal("k%d" % i), "f": literal("big%d" % i), "data": bytes([i]) * (8 * 1024 * 1024),
          "flate": True, "expect": "big%d" % i} for i in range(3)]
big_pdf, _ = build(tree=three)
refuse("excessive-output", big_pdf, 5, "charge")

# --- filesystem refusals ----------------------------------------------------------------------------------

check(True, "start filesystem cases")
link = FIX / "link.pdf"
link.symlink_to(FIX / "minimal.pdf")
expect(run("pdf", "validate", str(link)), 3, "input symlink")
expect(run("pdf", "validate", str(FIX)), 3, "input directory")
expect(run("pdf", "validate", str(FIX / "absent.pdf")), 7, "input missing")
fixture("zero.pdf", b"")
expect(run("pdf", "validate", str(FIX / "zero.pdf")), 4, "input empty")

IMG = str(FIX / "images.pdf")
rel = run("pdf", "extract-images", "--output-dir", "relative/path", IMG, cwd=BASE)
expect(rel, 3, "relative grant")
absent = BASE / "absent-grant"
expect(run("pdf", "extract-images", "--output-dir", str(absent), IMG), 3, "missing grant")
check(not absent.exists(), "missing grant is not created")
filegrant = BASE / "file-grant"
filegrant.write_bytes(b"x")
expect(run("pdf", "extract-images", "--output-dir", str(filegrant), IMG), 3, "grant that is a file")

g = grant()
rootlink = BASE / "rootlink"
rootlink.symlink_to(g)
expect(run("pdf", "extract-images", "--output-dir", str(rootlink), IMG), 3, "grant that is a link")
check(listing(g) == [], "linked grant stays empty")
anc = grant()
(anc / "sub").mkdir(mode=0o700)
os.chmod(anc / "sub", 0o700)
anclink = BASE / "anclink"
anclink.symlink_to(anc)
expect(run("pdf", "extract-images", "--output-dir", str(anclink / "sub"), IMG), 3, "link in an ancestor")
check(listing(anc / "sub") == [], "ancestor link target stays empty")
expect(run("pdf", "extract-images", "--output-dir", str(anc) + "/../" + anc.name + "/sub", IMG), 3, "dot dot component")
expect(run("pdf", "extract-images", "--output-dir", str(anc / "sub") + "/", IMG), 3, "trailing slash")
expect(run("pdf", "extract-images", "--output-dir", str(anc) + "//sub", IMG), 3, "empty component")
expect(run("pdf", "extract-images", "--output-dir", str(anc) + "/./sub", IMG), 3, "dot component")

for mode in (0o755, 0o750, 0o770, 0o500, 0o711):
    g = grant()
    os.chmod(g, mode)
    expect(run("pdf", "extract-images", "--output-dir", str(g), IMG), 3, f"mode {mode:o}")
    os.chmod(g, 0o700)
    check(listing(g) == [], f"mode {mode:o} publishes nothing")

# A dangling link and an occupied directory are never replaced or followed.
g = grant()
(g / "images").symlink_to(BASE / "nowhere")
before = os.lstat(g / "images")
expect(run("pdf", "extract-images", "--output-dir", str(g), IMG), 3, "dangling destination link")
after = os.lstat(g / "images")
check((before.st_ino, before.st_mode) == (after.st_ino, after.st_mode) and os.readlink(g / "images") == str(BASE / "nowhere"),
      "dangling link untouched")
check(listing(g) == ["images"] and not (BASE / "nowhere").exists(), "link target never created")

g = grant()
(g / "images").mkdir(mode=0o700)
sentinel = g / "images" / "image-0000.bin"
sentinel.write_bytes(b"sentinel")
ino = sentinel.stat().st_ino
expect(run("pdf", "extract-images", "--output-dir", str(g), IMG), 3, "occupied destination")
check(sentinel.read_bytes() == b"sentinel" and sentinel.stat().st_ino == ino, "occupant preserved")
check(listing(g) == ["images"] and listing(g / "images") == ["image-0000.bin"], "no staging left next to the occupant")

g = grant()
(g / "images").write_bytes(b"a regular file")
expect(run("pdf", "extract-images", "--output-dir", str(g), IMG), 3, "destination is a file")
check((g / "images").read_bytes() == b"a regular file", "file occupant preserved")

# A second extraction into the same grant is refused and changes nothing.
g = grant()
expect(run("pdf", "extract-images", "--output-dir", str(g), IMG), 0, "first extraction")
snapshot = {p.name: p.read_bytes() for p in (g / "images").iterdir()}
expect(run("pdf", "extract-images", "--output-dir", str(g), IMG), 3, "second extraction")
check({p.name: p.read_bytes() for p in (g / "images").iterdir()} == snapshot, "first batch unchanged")
expect(run("pdf", "extract-attachments", "--output-dir", str(g), str(FIX / "atts.pdf")), 0,
       "the other kind uses its own directory")
check(listing(g) == ["attachments", "images"], "two kinds side by side")

# Late reporting failure: stdout closed after the directory was committed.
g = grant()
late = run("pdf", "extract-images", "--output-dir", str(g), IMG, close_stdout=True)
check(late.returncode == 1, f"closed stdout exits 1, got {late.returncode}")
check(b"published" in late.stderr, f"late failure says the output was published: {late.stderr!r}")
check(listing(g) == ["images"], "the committed directory stays")

# Standard error is fixed text and never carries the document or paths.
secret = FIX / "secret-name-42.pdf"
secret.write_bytes(b"%PDF-1.7\nsecret-payload-marker\n")
for verb in ("validate", "images", "attachments"):
    p = run("pdf", verb, str(secret))
    check(b"secret" not in p.stderr and b"marker" not in p.stderr, f"{verb}: diagnostic omits names and payloads")

shutil.rmtree(BASE, ignore_errors=True)
if FAILED:
    sys.exit(f"{len(FAILED)} check(s) failed")
print("pdfinspect CLI checks passed")
