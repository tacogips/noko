"""Real CLI checks for the PDF write verbs (verify:pdf-write).

Usage: python -B check.py ABSOLUTE_PATH_TO_NOKO

Fixtures come from oracle.py below a private directory under TMPDIR. Results
are read back with `noko pdf info|pages|text|outline` and with CoreGraphics,
which does not share code with the writer. No network, no user data.
"""
import ctypes
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
from concurrent.futures import ThreadPoolExecutor
from functools import partial
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import oracle  # noqa: E402

if len(sys.argv) != 2 or not os.path.isabs(sys.argv[1]):
    sys.exit("usage: check.py ABSOLUTE_PATH_TO_NOKO")
NOKO = sys.argv[1]
TIMEOUT = 1800
FAILED = []
BASE = Path(os.path.realpath(tempfile.mkdtemp(prefix="pdfwrite-check.")))


def check(cond, what):
    if not cond:
        FAILED.append(what)
        print("FAIL:", what, flush=True)


def run(*args, stdin=None, close_stdout=False):
    command = [NOKO, "pdf", *map(str, args)]
    if close_stdout:
        command = ["/bin/sh", "-c", 'exec "$0" "$@" >&-', *command]
    return subprocess.run(command, capture_output=True, timeout=TIMEOUT, input=stdin)


# --- CoreGraphics -------------------------------------------------------------------------------

CF = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
CG = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")


def _sig(lib, name, restype, *argtypes):
    f = getattr(lib, name)
    f.restype, f.argtypes = restype, list(argtypes)
    return f


P = ctypes.c_void_p
url_create = _sig(CF, "CFURLCreateFromFileSystemRepresentation", P, P, ctypes.c_char_p, ctypes.c_long, ctypes.c_bool)
cf_release = _sig(CF, "CFRelease", None, P)
data_ptr = _sig(CF, "CFDataGetBytePtr", P, P)
data_len = _sig(CF, "CFDataGetLength", ctypes.c_long, P)
string_get = _sig(CF, "CFStringGetCString", ctypes.c_bool, P, ctypes.c_char_p, ctypes.c_long, ctypes.c_uint32)
doc_open = _sig(CG, "CGPDFDocumentCreateWithURL", P, P)
doc_release = _sig(CG, "CGPDFDocumentRelease", None, P)
doc_encrypted = _sig(CG, "CGPDFDocumentIsEncrypted", ctypes.c_bool, P)
doc_unlock = _sig(CG, "CGPDFDocumentUnlockWithPassword", ctypes.c_bool, P, ctypes.c_char_p)
doc_unlocked = _sig(CG, "CGPDFDocumentIsUnlocked", ctypes.c_bool, P)
doc_pages = _sig(CG, "CGPDFDocumentGetNumberOfPages", ctypes.c_size_t, P)
doc_page = _sig(CG, "CGPDFDocumentGetPage", P, P, ctypes.c_size_t)
doc_info = _sig(CG, "CGPDFDocumentGetInfo", P, P)
page_dict = _sig(CG, "CGPDFPageGetDictionary", P, P)
dict_stream = _sig(CG, "CGPDFDictionaryGetStream", ctypes.c_bool, P, ctypes.c_char_p, ctypes.POINTER(P))
dict_string = _sig(CG, "CGPDFDictionaryGetString", ctypes.c_bool, P, ctypes.c_char_p, ctypes.POINTER(P))
string_text = _sig(CG, "CGPDFStringCopyTextString", P, P)
stream_data = _sig(CG, "CGPDFStreamCopyData", P, P, ctypes.POINTER(ctypes.c_int))


def native(path, password=None):
    """(encrypted, unlocked, [page content bytes], title or None), or None."""
    raw = os.fsencode(path)
    url = url_create(None, raw, len(raw), False)
    doc = doc_open(url)
    cf_release(url)
    if not doc:
        return None
    try:
        encrypted = doc_encrypted(doc)
        if encrypted and password is not None:
            doc_unlock(doc, password.encode("ascii"))
        if not doc_unlocked(doc):
            return encrypted, False, [], None
        contents = []
        for number in range(1, doc_pages(doc) + 1):
            stream = P()
            if not dict_stream(page_dict(doc_page(doc, number)), b"Contents", ctypes.byref(stream)):
                contents.append(None)
                continue
            fmt = ctypes.c_int()
            data = stream_data(stream, ctypes.byref(fmt))
            contents.append(ctypes.string_at(data_ptr(data), data_len(data)))
            cf_release(data)
        title = None
        info = doc_info(doc)
        value = P()
        if info and dict_string(info, b"Title", ctypes.byref(value)):
            text = string_text(value)
            buf = ctypes.create_string_buffer(1024)
            if string_get(text, buf, len(buf), 0x08000100):  # UTF-8
                title = buf.value.decode("utf-8")
            cf_release(text)
        return encrypted, True, contents, title
    finally:
        doc_release(doc)


def marks(contents):
    out = []
    for data in contents:
        start = data.index(b"(") + 1
        out.append(data[start:data.index(b")", start)].decode("ascii"))
    return out


# --- helpers ------------------------------------------------------------------------------------


class Area:
    """One private directory per independent section: inputs beside out/."""

    def __init__(self, name):
        self.root = BASE / name
        self.out = self.root / "out"
        self.out.mkdir(parents=True)
        self.inputs = {}

    def put(self, name, data):
        path = self.root / name
        path.write_bytes(data)
        self.inputs[path] = hashlib.sha256(data).digest()
        return path

    def inputs_unchanged(self):
        for path, digest in self.inputs.items():
            check(hashlib.sha256(path.read_bytes()).digest() == digest, f"{path.name} was modified")

    def names(self):
        return sorted(str(p.relative_to(self.out)) for p in self.out.rglob("*"))


def succeed(what, *args, **kwargs):
    proc = run(*args, **kwargs)
    check(proc.returncode == 0, f"{what}: exit {proc.returncode} stderr={proc.stderr!r}")
    check(proc.stderr == b"", f"{what}: stderr {proc.stderr!r}")
    if proc.returncode != 0:
        return {}
    return json.loads(proc.stdout)


def refused(area, what, code, *args, **kwargs):
    before = area.names()
    proc = run(*args, **kwargs)
    check(proc.returncode == code, f"{what}: exit {proc.returncode} (want {code}) stderr={proc.stderr!r}")
    check(proc.stdout == b"", f"{what}: stdout {proc.stdout!r}")
    check(proc.stderr.startswith(b"noko: "), f"{what}: diagnostic {proc.stderr!r}")
    check(str(BASE).encode() not in proc.stderr, f"{what}: diagnostic names a path")
    check(area.names() == before, f"{what}: names changed to {area.names()}")


def texts(path):
    doc = succeed(f"text {path.name}", "text", path)
    return [page["text"].strip() for page in doc.get("pages", [])]


def rotations(path):
    doc = succeed(f"pages {path.name}", "pages", path)
    return [page["rotation"] for page in doc.get("pages", [])]


A = [("A-1", 200, 300), ("A-2", 210, 310), ("A-3", 220, 320)]
B = [("B-1", 400, 500), ("B-2", 410, 510)]

# --- sections -----------------------------------------------------------------------------------


def pages_section():
    area = Area("pages")
    a = area.put("a.pdf", oracle.document(A, title="Alpha", outline=True))
    b = area.put("b.pdf", oracle.document(B, title="Beta"))
    check(texts(a) == ["A-1", "A-2", "A-3"], "fixture a reads back")

    out = area.out / "merged.pdf"
    result = succeed("merge", "merge", a, b, "--output", out)
    check(result.get("operation") == "merge" and result.get("outputs") == [str(out)], f"merge line {result}")
    check(texts(out) == ["A-1", "A-2", "A-3", "B-1", "B-2"], "merge order")
    succeed("validate merged", "validate", out)

    cases = [
        ("extract", ["extract-pages", a, "--pages", "3,1"], ["A-3", "A-1"]),
        ("delete", ["delete-pages", a, "--pages", "2"], ["A-1", "A-3"]),
        ("reorder", ["reorder", a, "--order", "3,2,1"], ["A-3", "A-2", "A-1"]),
        ("optimize", ["optimize", a], ["A-1", "A-2", "A-3"]),
    ]
    for name, args, want in cases:
        out = area.out / f"{name}.pdf"
        result = succeed(name, *args, "--output", out)
        check(texts(out) == want, f"{name} pages")
        native_view = native(out)
        check(native_view is not None and marks(native_view[2]) == want, f"{name} CoreGraphics pages")
    check((area.out / "optimize.pdf").stat().st_size > 0, "optimize wrote bytes")

    # The reordered bookmarks still name their own page.
    outline = succeed("outline", "outline", area.out / "reorder.pdf")
    got = [(item["title"], item["page"]) for item in outline.get("items", [])]
    check(got == [("to A-1", 3), ("to A-2", 2), ("to A-3", 1)], f"reorder outline {got}")
    outline = succeed("outline subset", "outline", area.out / "extract.pdf")
    got = [(item["title"], item["page"]) for item in outline.get("items", []) if item["page"] is not None]
    check(got == [("to A-1", 2), ("to A-3", 1)], f"extract outline {got}")

    for name, degrees, want in (("plus", "90", 90), ("minus", "-90", 270)):
        out = area.out / f"rotate-{name}.pdf"
        succeed(f"rotate {name}", "rotate", a, "--pages", "1,3", "--degrees", degrees, "--output", out)
        check(rotations(out) == [want, 0, want], f"rotate {name}")

    result = succeed("split each", "split", a, "--each-page", "--output-dir", area.out / "each")
    check(len(result.get("outputs", [])) == 3, "split each outputs")
    for number, (mark, _, _) in enumerate(A, 1):
        check(texts(area.out / "each" / f"part-{number}.pdf") == [mark], f"split part {number}")
    succeed("split ranges", "split", a, "--ranges", "1-2;3", "--output-dir", area.out / "ranges")
    check(texts(area.out / "ranges" / "part-1.pdf") == ["A-1", "A-2"], "ranges part 1")
    check(texts(area.out / "ranges" / "part-2.pdf") == ["A-3"], "ranges part 2")

    check(not any(Path(n).name.startswith(".noko-pdf-") for n in area.names()), "no staging name is left")
    area.inputs_unchanged()


def metadata_section():
    area = Area("metadata")
    a = area.put("a.pdf", oracle.document(A, title="Alpha"))
    titled = area.out / "titled.pdf"
    succeed("set-metadata", "set-metadata", a, "--title", "Gamma \u65e5\u672c", "--output", titled)
    view = native(titled)
    check(view is not None and view[3] == "Gamma \u65e5\u672c", f"title {view}")
    for name, args in (("cleared", ["clear-metadata", titled]), ("flag", ["set-metadata", titled, "--clear-metadata"])):
        out = area.out / f"{name}.pdf"
        succeed(name, *args, "--output", out)
        view = native(out)
        check(view is not None and view[3] is None, f"{name} has no title")
        check(b"/Title" not in out.read_bytes(), f"{name} keeps no title object")
    area.inputs_unchanged()


def encryption_section():
    area = Area("encryption")
    want = ["A-1", "A-2", "A-3"]
    user = area.put("user.txt", b"user-pw\n")
    owner = area.put("owner.txt", b"owner-pw\n")
    wrong = area.put("wrong.txt", b"not-it\n")
    plain = area.put("plain.pdf", oracle.document(A, title="Alpha"))

    for revision in (3, 4, 6):
        source = area.put(f"r{revision}.pdf", oracle.encrypted_document(revision, "user-pw", "owner-pw", A, "Alpha"))
        view = native(source, "user-pw")
        check(view is not None and view[0] and view[1] and marks(view[2]) == want, f"R{revision} fixture opens natively")
        for who, secret in (("user", user), ("owner", owner)):
            out = area.out / f"r{revision}-{who}.pdf"
            succeed(f"decrypt R{revision} {who}", "decrypt", source, "--password-file", secret, "--output", out)
            view = native(out)
            check(view is not None and not view[0] and marks(view[2]) == want and view[3] == "Alpha",
                  f"R{revision} {who} decrypted result {view}")
        refused(area, f"R{revision} wrong password", 6, "decrypt", source, "--password-file", wrong,
                "--output", area.out / "no.pdf")
        refused(area, f"R{revision} no password", 6, "decrypt", source, "--output", area.out / "no.pdf")

    for algorithm in ("aes-256", "aes-128"):
        out = area.out / f"{algorithm}.pdf"
        proc = run("encrypt", plain, "--user-password-file", user, "--owner-password-file", owner,
                   "--algorithm", algorithm, "--output", out)
        check(proc.returncode == 0 and proc.stderr == b"", f"encrypt {algorithm}: {proc.stderr!r}")
        check(b"user-pw" not in proc.stdout and b"owner-pw" not in proc.stdout, "no password in the result")
        if proc.returncode != 0:
            continue
        data = out.read_bytes()
        check(b"Alpha" not in data and b"(A-1)" not in data, f"{algorithm} hides strings and streams")
        for secret in ("user-pw", "owner-pw"):
            view = native(out, secret)
            check(view is not None and view[0] and view[1] and marks(view[2]) == want and view[3] == "Alpha",
                  f"{algorithm} opens with {secret}: {view}")
        view = native(out, "not-it")
        check(view is not None and view[0] and not view[1], f"{algorithm} stays locked")
        back = area.out / f"{algorithm}-back.pdf"
        succeed(f"round trip {algorithm}", "decrypt", out, "--password-file", "/dev/fd/0", "--output", back,
                stdin=b"user-pw\r\n")
        check(texts(back) == want, f"{algorithm} round trip pages")
    area.inputs_unchanged()


def refusal_section():
    area = Area("refusals")
    a = area.put("a.pdf", oracle.document(A))
    damaged = area.put("damaged.pdf", b"%PDF-1.7\nnothing here\n")
    huge = area.put("huge.txt", b"p" * 4097)
    pw = area.put("pw.txt", b"pw")
    taken = area.put("taken.pdf", b"keep me")
    out = area.out / "o.pdf"

    refused(area, "usage", 2, "merge", a, a)
    refused(area, "page range", 2, "extract-pages", a, "--pages", "4", "--output", out)
    refused(area, "nothing left", 2, "delete-pages", a, "--pages", "1-", "--output", out)
    refused(area, "existing output", 3, "optimize", a, "--output", taken)
    refused(area, "output is the input", 3, "optimize", a, "--output", a)
    refused(area, "missing directory", 3, "optimize", a, "--output", area.out / "absent" / "o.pdf")
    refused(area, "damaged input", 4, "optimize", damaged, "--output", out)
    refused(area, "rc4 create", 4, "encrypt", a, "--user-password-file", pw, "--algorithm", "rc4-128", "--output", out)
    refused(area, "long password file", 5, "encrypt", a, "--user-password-file", huge, "--output", out)
    refused(area, "absent password file", 7, "encrypt", a, "--user-password-file", area.root / "none",
            "--output", out)
    check(taken.read_bytes() == b"keep me", "an existing file is untouched")

    proc = run("optimize", a, "--output", out, close_stdout=True)
    check(proc.returncode == 1, f"closed stdout: exit {proc.returncode}")
    check(b"published" in proc.stderr, f"closed stdout: {proc.stderr!r}")
    check(area.names() == ["o.pdf"], f"closed stdout keeps the output: {area.names()}")

    proc = run("merge", "--help")
    check(proc.returncode == 0 and b"noko pdf merge" in proc.stdout, "help")
    area.inputs_unchanged()


def run_bounded(jobs):
    """Runs independent jobs, at most two at a time, and raises the first
    failure only after every job has ended. No job submits to this pool.
    Returns the number of jobs that ended and the peak number active."""
    lock = threading.Lock()
    seen = {"active": 0, "peak": 0, "ended": 0}

    def counted(job):
        with lock:
            seen["active"] += 1
            seen["peak"] = max(seen["peak"], seen["active"])
        try:
            job()
        finally:
            with lock:
                seen["active"] -= 1
                seen["ended"] += 1

    with ThreadPoolExecutor(max_workers=2) as pool:
        errors = [future.exception() for future in [pool.submit(counted, job) for job in jobs]]
    for error in errors:
        if error is not None:
            raise error
    return seen["ended"], seen["peak"]


def check_runner():
    """Control: a failing job propagates and the others still run."""
    ran = []

    def fail():
        raise RuntimeError("injected")

    try:
        run_bounded([fail, *[lambda i=i: ran.append(i) for i in range(5)]])
        check(False, "an injected job failure did not propagate")
    except RuntimeError:
        pass
    check(sorted(ran) == list(range(5)), f"jobs after a failure: {ran}")


def stall_jobs():
    """Silent password pipes and a full stdout end in a bounded failure (30 s
    each). Returns the area and its six independent jobs; each closes its own
    pipe."""
    area = Area("stall")
    a = area.put("a.pdf", oracle.document(A))
    secret = b"zq-canary"

    def silent(blocking, prefix):
        reader, writer = os.pipe()
        try:
            os.set_blocking(reader, blocking)
            if prefix:
                os.write(writer, prefix)
            out = area.out / f"{int(blocking)}-{len(prefix)}.pdf"
            proc = subprocess.run([NOKO, "pdf", "encrypt", str(a), "--user-password-file", f"/dev/fd/{reader}",
                                   "--output", str(out)], pass_fds=(reader,), capture_output=True, timeout=TIMEOUT)
            what = f"silent password pipe blocking={blocking} prefix={len(prefix)}"
            check(proc.returncode == 7, f"{what}: exit {proc.returncode} {proc.stderr!r}")
            check(b"reading the password file failed" in proc.stderr, f"{what}: {proc.stderr!r}")
            check(secret not in proc.stdout + proc.stderr, f"{what}: the password was printed")
            check(os.get_blocking(reader) == blocking, f"{what}: the caller's flags changed")
        finally:
            os.close(reader)
            os.close(writer)

    def stalled(argv, diagnostic):
        reader, writer = os.pipe()
        try:
            os.set_blocking(writer, False)
            # A blocking writer would hang the filling loop.
            if os.get_blocking(writer):
                check(False, f"full stdout {argv[:2]}: the pipe stayed blocking")
                return
            for size in (4096, 1):
                try:
                    while True:
                        os.write(writer, b"x" * size)
                except BlockingIOError:
                    pass
            proc = subprocess.run([NOKO, *argv], stdout=writer, stderr=subprocess.PIPE, timeout=TIMEOUT)
            check(proc.returncode == 1, f"full stdout {argv[:2]}: exit {proc.returncode} {proc.stderr!r}")
            check(proc.stderr == diagnostic, f"full stdout {argv[:2]}: {proc.stderr!r}")
        finally:
            os.close(reader)
            os.close(writer)

    jobs = [partial(silent, blocking, prefix) for blocking in (True, False) for prefix in (b"", secret)]
    # `workflow --help` is answered by flowgraph, which takes the injected writer.
    jobs += [partial(stalled, ["pdf", "info", str(a)], b"noko: error: writing the result failed\n"),
             partial(stalled, ["workflow", "--help"], b"noko: workflow: write_failed\n")]
    return area, jobs


try:
    check_runner()
    stall_area, stalls = stall_jobs()
    ended, peak = run_bounded([pages_section, metadata_section, encryption_section, refusal_section, *stalls])
    check(ended == 10 and peak <= 2, f"{ended} jobs ended with a peak of {peak}")
    check(stall_area.names() == [], f"a failed password read left {stall_area.names()}")
    stall_area.inputs_unchanged()
finally:
    shutil.rmtree(BASE, ignore_errors=True)

if FAILED:
    sys.exit(f"{len(FAILED)} PDF write checks failed")
print("PDF write checks passed")
