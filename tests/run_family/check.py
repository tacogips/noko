"""Real multi-process checks for local child reservations (run-child, resume-child,
cancel-child and `session family`).

Usage: python check.py PLAIN_NONE PLAIN_SPEED DRIVER_NONE DRIVER_SPEED

All four arguments are absolute paths of built `noko` executables. The plain
builds are the shipped debug (-o:none) and optimized (-o:speed) binaries. The
driver builds are the same sources built with -define:RUNHOST_DRIVER=true, the
one existing test-only harness. It reads RH_CRASH_POINT (exit 42 at a named
coordinator point, optional ":N" for the Nth hit) and RH_PAUSE_POINT
(SIGSTOP at after_create). Production binaries carry no such switch, and the
plain builds are also checked to ignore both variables.

Cut names and the family hits they select:
  before_initial_receipt  the journal exists, no receipt yet
  after_create            the initial receipt is published
  after_reserve           parent call reservation committed
  after_dispatch:1        child Start committed
  after_dispatch:2        child job dispatched, not settled
  after_result_sync       child job settled
  after_receipt_commit    parent publication committed

Every expected byte below is written here from the contract, never produced by
the code under test. Revisions and chain digests are checked by shape, and for
equality across runs, restarts and both compile modes. There is no network,
provider, credential or service. Standard library only.
"""
import hashlib
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

if len(sys.argv) != 5 or not any(sys.argv[1:]) or not all(os.path.isabs(a) and os.access(a, os.X_OK) for a in sys.argv[1:] if a):
    sys.exit("usage: check.py PLAIN_NONE PLAIN_SPEED DRIVER_NONE DRIVER_SPEED (absolute executables)")
MODES = check_modes.given([("none", sys.argv[1], sys.argv[3]), ("speed", sys.argv[2], sys.argv[4])])
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from odin_paths import build_dir  # noqa: E402
sys.path.insert(0, str(ROOT / "odin/runhost"))
from scratch import active_run  # noqa: E402

RUN = active_run()
WORK = Path(tempfile.mkdtemp(prefix="runfamily-", dir=RUN if RUN else build_dir(ROOT))).resolve()
HOME = WORK / "home"
CWD = WORK / "cwd"
DOCS = WORK / "docs"
for d in (HOME, CWD, DOCS):
    d.mkdir(mode=0o700)
CANARY = "CANARY-run-family-9d41"
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(WORK), "TMP": str(WORK), "TEMP": str(WORK),
       "ANTHROPIC_API_KEY": CANARY, "OPENAI_API_KEY": CANARY, "NOKO_CANARY": CANARY}

failures = []
checked = 0
procs = []
OUTPUTS = []  # every stdout and stderr, scanned for the canary at the end


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)


def run(binary, args, crash=None, extra=None, timeout=60):
    env = dict(ENV)
    if crash:
        env["RH_CRASH_POINT"] = crash
    if extra:
        env.update(extra)
    p = subprocess.run([binary, *map(str, args)], stdin=subprocess.DEVNULL, capture_output=True, env=env,
                       cwd=CWD, timeout=timeout)
    OUTPUTS.append(p.stdout + p.stderr)
    return p


def sha(data):
    return hashlib.sha256(data).hexdigest()


# ---------------------------------------------------------------------------
# Workflow documents, written independently of the code under test.

def wf(wid, nodes, steps, edges):
    doc = {
        "format": "noko-local-v1", "id": wid, "entryStepId": steps[0][0],
        "nodes": [dict(id=n[0], kind=n[1], **({"text": n[2]} if len(n) > 2 else {})) for n in nodes],
        "steps": [{"id": s, "nodeId": n} for s, n in steps],
        "transitions": [{"fromStepId": a, "target": {"kind": "local", "toStepId": b}} for a, b in edges],
    }
    return json.dumps(doc, separators=(",", ":")).encode()


PARENT = wf("parent", [("lit", "literal", "seed"), ("p", "pass")], [("a", "lit"), ("b", "p"), ("c", "p")], [("a", "b"), ("b", "c")])
CHILD_OK = wf("child", [("p", "pass"), ("lit", "literal", "child-sink")], [("a", "p"), ("b", "lit")], [("a", "b")])
CHILD_OTHER = wf("child", [("p", "pass"), ("lit", "literal", "other-sink-bytes")], [("a", "p"), ("b", "lit")], [("a", "b")])
CHILD_PASS = wf("child", [("p", "pass")], [("a", "p"), ("b", "p")], [("a", "b")])
CHILD_FAIL = wf("child", [("p", "pass"), ("f", "fail")], [("a", "p"), ("b", "f")], [("a", "b")])
SAME_ID = wf("parent", [("p", "pass"), ("lit", "literal", "child-sink")], [("a", "p"), ("b", "lit")], [("a", "b")])
CHILD_THREE = wf("child", [("p", "pass"), ("lit", "literal", "x")], [("a", "p"), ("b", "p"), ("c", "lit")], [("a", "b"), ("b", "c")])
CHILD_BRANCH = wf("child", [("p", "pass"), ("lit", "literal", "x")], [("a", "p"), ("b", "lit"), ("c", "lit")], [("a", "b"), ("a", "c")])
CHILD_CYCLE = wf("child", [("p", "pass")], [("a", "p"), ("b", "p")], [("a", "b"), ("b", "a")])
CHILD_ENTRY_LIT = wf("child", [("lit", "literal", "x")], [("a", "lit")], [])
PARENT_FOUR = wf("parent", [("lit", "literal", "seed"), ("p", "pass")], [("a", "lit"), ("b", "p"), ("c", "p"), ("d", "p")], [("a", "b"), ("b", "c"), ("c", "d")])
PARENT_NOLIT = wf("parent", [("p", "pass")], [("a", "p"), ("b", "p"), ("c", "p")], [("a", "b"), ("b", "c")])
PARENT_EMPTY = wf("parent", [("lit", "literal", ""), ("p", "pass")], [("a", "lit"), ("b", "p"), ("c", "p")], [("a", "b"), ("b", "c")])

_doc_n = 0


def put_doc(data):
    global _doc_n
    _doc_n += 1
    path = DOCS / f"doc{_doc_n}.json"
    path.write_bytes(data)
    path.chmod(0o600)
    return str(path)


PARENT_F = put_doc(PARENT)
CHILD_F = put_doc(CHILD_OK)
PDEF, CDEF = sha(PARENT), sha(CHILD_OK)

# ---------------------------------------------------------------------------
# Independent expected rows.

HELP = {
    "run-child": ("usage: noko workflow run-child --store ROOT --run-id N [--max-steps K] [--deadline-ms D] PARENT CHILD\n"
                  "Binds the second step of PARENT to one call of CHILD and runs both under one journal.\n"
                  'example: noko workflow run-child --store "$ROOT" --run-id 7 "$PARENT" "$CHILD"\n').encode(),
    "resume-child": b"usage: noko workflow resume-child --store ROOT --run-id N\n",
    "cancel-child": b"usage: noko workflow cancel-child --store ROOT --run-id N\n",
}
HELP_SESSION = b"usage: noko session family N --store ROOT [--output json]\n"
SESSION_USAGE = b"noko session: error: usage\n"
SESSION_UNAVAILABLE = b"noko session: error: confirmed receipt unavailable\n"


def jl(v):
    vals = v if isinstance(v, tuple) else (v,)
    return b"(?:" + b"|".join(b"null" if x is None else b'"' + re.escape(x.encode()) + b'"' for x in vals) + b")"


def tl(v):
    vals = v if isinstance(v, tuple) else (v,)
    return b"(?:" + b"|".join(re.escape(b"-" if x is None else x.encode()) for x in vals) + b")"


def e(s):
    return re.escape(s.encode())


def json_rows(rid, pdef, cdef, link, term, child=None):
    """child is None or (attempt, phase, terminal). Alternatives are tuples."""
    pat = (e('{"rows":[{"sessionId":"%d","role":"root","revision":"' % rid) + rb"(\d+)" + e('","digest":"') + rb"([0-9a-f]{64})"
           + e('","definition":"%s","link":' % pdef) + jl(link) + e(',"terminal":') + jl(term) + e("}"))
    if child:
        attempt, phase, cterm = child
        pat += (e(',{"sessionId":"%d","role":"child","ordinal":"1","parent":"%d","definition":"%s","attempt":"' % (rid, rid, cdef))
                + e(attempt) + e('","phase":') + jl(phase) + e(',"terminal":') + jl(cterm) + e("}"))
    return re.compile(pat + e("]}\n"))


def text_rows(rid, pdef, cdef, link, term, child=None):
    pat = (e("root sessionId=%d revision=" % rid) + rb"(\d+)" + e(" digest=") + rb"([0-9a-f]{64})"
           + e(" definition=%s link=" % pdef) + tl(link) + e(" terminal=") + tl(term) + e("\n"))
    if child:
        attempt, phase, cterm = child
        pat += (e("child sessionId=%d ordinal=1 parent=%d definition=%s attempt=%s phase=" % (rid, rid, cdef, attempt))
                + tl(phase) + e(" terminal=") + tl(cterm) + e("\n"))
    return re.compile(pat)


def rev_of(pattern, data):
    m = pattern.fullmatch(data)
    return int(m.group(1)) if m else None


def rows_of_json(data):
    return json.loads(data)["rows"]


def first_row(data):
    try:
        return rows_of_json(data)[0]
    except (ValueError, KeyError, IndexError, TypeError):
        return {}


def rows_of_text(data):
    rows = []
    for line in data.decode().splitlines():
        parts = line.split(" ")
        row = {"role": parts[0]}
        for kv in parts[1:]:
            k, v = kv.split("=", 1)
            row[k] = None if v == "-" else v
        rows.append(row)
    return rows


def same_view(js, tx):
    """The JSON and text renderings carry the same fields and values."""
    try:
        a, b = rows_of_json(js), rows_of_text(tx)
    except (ValueError, KeyError, IndexError):
        return False
    if len(a) != len(b):
        return False
    for ja, tb in zip(a, b):
        if set(ja) != set(tb):
            return False
        if any(ja[k] != tb[k] for k in ja):
            return False
    return True


# ---------------------------------------------------------------------------
# Store helpers.

_store_n = 0


def new_store(tag):
    global _store_n
    _store_n += 1
    path = WORK / f"s{_store_n}-{tag}"
    path.mkdir(mode=0o700)
    path.chmod(0o700)
    return str(path)


def tree(root, skip=("owner.lock",)):
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in dirs:
            seen[os.path.relpath(os.path.join(base, name), root)] = "dir"
        for name in files:
            if name in skip:
                continue
            p = os.path.join(base, name)
            rel = os.path.relpath(p, root)
            if os.path.islink(p):
                seen[rel] = "link:" + os.readlink(p)
            else:
                try:
                    with open(p, "rb") as fh:
                        seen[rel] = sha(fh.read())
                except PermissionError:
                    # A deliberately denied file cannot be hashed. Its identity is its mode and size,
                    # so a refused call that touched it still shows up as a difference.
                    st = os.stat(p)
                    seen[rel] = f"denied:{st.st_mode & 0o7777:o}:{st.st_size}:{st.st_mtime_ns}"
    return seen


def jdir(store, rid):
    return Path(store) / f"{rid:016x}"


def hdir(store, rid):
    return Path(store) / f"h-{rid:016x}"


def flip(path, offset=-1):
    data = bytearray(Path(path).read_bytes())
    data[offset] ^= 0x01
    Path(path).write_bytes(bytes(data))


def leaks(store):
    """The authoring literals must stay out of the journal, the binding and the receipt.
    The host directory also holds the exact immutable inputs by design, which are skipped."""
    found = []
    for base, dirs, files in os.walk(store):
        if os.path.basename(base).startswith("h-"):
            files = [n for n in files if n in ("fbind", "frcpt")]
        for name in files:
            data = Path(base, name).read_bytes()
            for needle in (b"seed", b"child-sink", CANARY.encode()):
                if needle in data:
                    found.append((name, needle))
    return found


def family_args(verb, store, rid, *extra):
    return [str(a) for a in ("workflow", verb, "--store", store, "--run-id", rid, *extra)]


def run_child(binary, store, rid, parent=PARENT_F, child=CHILD_F, *opts, crash=None, extra=None):
    return run(binary, family_args("run-child", store, rid, *opts, parent, child), crash=crash, extra=extra)


def read(binary, store, rid, json_out=True):
    args = ["session", "family", rid, "--store", store] + (["--output", "json"] if json_out else [])
    return run(binary, args)


def resume(binary, store, rid):
    return run(binary, family_args("resume-child", store, rid))


def cancel(binary, store, rid):
    return run(binary, family_args("cancel-child", store, rid))


def quiet_fail(proc, code, what, stderr_prefix=b"noko: workflow "):
    check(proc.returncode == code and proc.stdout == b"" and proc.stderr.startswith(stderr_prefix),
          f"{what}: exit {proc.returncode} stdout {proc.stdout[:60]!r} stderr {proc.stderr[:80]!r}")


# ---------------------------------------------------------------------------
# One pass per compile mode.

BASE_REV = {}  # mode -> (full success revision, step_limit revision)
SUCCESS_REV = {}


def success_rows(rid, link="consumed", term="succeeded", cphase="consumed", cterm="succeeded"):
    return (json_rows(rid, PDEF, CDEF, link, term, ("2", cphase, cterm)),
            text_rows(rid, PDEF, CDEF, link, term, ("2", cphase, cterm)))


def mode_checks(mode, plain, drv):
    tag = mode
    # 1. Discovery and help. Exact bytes, no store touched, no stderr.
    for verb, text in HELP.items():
        p = run(plain, ["workflow", verb, "--help"])
        check(p.returncode == 0 and p.stdout == text and p.stderr == b"", f"{tag} {verb} --help bytes")
    p = run(plain, ["session", "family", "--help"])
    check(p.returncode == 0 and p.stdout == HELP_SESSION and p.stderr == b"", f"{tag} session family --help bytes")
    index = run(plain, ["--help"]).stdout
    for line in (b"  noko.workflow.run-child  ", b"  noko.workflow.resume-child  ", b"  noko.workflow.cancel-child  ", b"  noko.session.family  ",
                 b"    syntax:  noko workflow run-child --store ROOT --run-id N [--max-steps K] [--deadline-ms D] PARENT CHILD\n",
                 b"    syntax:  noko workflow resume-child --store ROOT --run-id N\n",
                 b"    syntax:  noko workflow cancel-child --store ROOT --run-id N\n",
                 b"    syntax:  noko session family N --store ROOT [--output json]\n"):
        check(index.count(line) == 1, f"{tag} root index lists {line.strip()[:48]!r} once")

    # 2. Malformed input. Usage exits 2 before any storage is opened.
    store = new_store("usage")
    before = tree(store)
    bad = [
        ["workflow", "run-child"],
        ["workflow", "run-child", "--store", store, "--run-id", "7", PARENT_F],
        ["workflow", "run-child", "--store", store, "--run-id", "7", PARENT_F, CHILD_F, "extra"],
        ["workflow", "run-child", "--store", store, "--run-id", "0", PARENT_F, CHILD_F],
        ["workflow", "run-child", "--store", store, "--run-id", "07", PARENT_F, CHILD_F],
        ["workflow", "run-child", "--store", store, "--run-id", "x", PARENT_F, CHILD_F],
        ["workflow", "run-child", "--store", "relative", "--run-id", "7", PARENT_F, CHILD_F],
        ["workflow", "run-child", "--run-id", "7", "--store", store, PARENT_F, CHILD_F],
        ["workflow", "run-child", "--store", store, "--run-id", "7", "--max-steps", "0", PARENT_F, CHILD_F],
        ["workflow", "run-child", "--store", store, "--run-id", "7", "--max-steps", "257", PARENT_F, CHILD_F],
        ["workflow", "run-child", "--store", store, "--run-id", "7", "--max-steps", "6", "--max-steps", "6", PARENT_F, CHILD_F],
        ["workflow", "run-child", "--store", store, "--run-id", "7", "--max-steps", "+6", PARENT_F, CHILD_F],
        ["workflow", "run-child", "--store", store, "--run-id", "7", "--deadline-ms", "86399001", PARENT_F, CHILD_F],
        ["workflow", "run-child", "--store", store, "--run-id", "7", "--deadline-ms", "0", PARENT_F, CHILD_F],
        ["workflow", "run-child", "--store", store, "--run-id", "7", "--unknown", "1", PARENT_F, CHILD_F],
        ["workflow", "run-child", "--store", store, "--run-id", "7", "-p", CHILD_F],
        ["workflow", "run-child", "--help", "extra"],
        ["workflow", "resume-child", "--store", store],
        ["workflow", "resume-child", "--store", store, "--run-id", "7", "extra"],
        ["workflow", "resume-child", "--store", store, "--run-id", "7", "--max-steps", "3"],
        ["workflow", "resume-child", "--store", store, "--run-id", "7", "--deadline-ms", "5"],
        ["workflow", "resume-child", "--store", store, "--run-id", "7", PARENT_F],
        ["workflow", "cancel-child", "--store", store, "--run-id", "7", CHILD_F],
        ["workflow", "cancel-child", "--store", store, "--run-id", "7", "--max-steps", "3"],
        ["workflow", "cancel-child", "--help", "--store", store],
    ]
    for argv in bad:
        p = run(plain, argv)
        verb = argv[1]
        quiet_fail(p, 2, f"{tag} usage {argv[1:3]}", b"noko: workflow %s: usage\n" % verb.encode())
        check(p.stderr == b"noko: workflow %s: usage\n" % verb.encode(), f"{tag} usage stderr {argv[1:3]} {p.stderr!r}")
    for argv in (["session", "family"], ["session", "family", "7"], ["session", "family", "7", "--store"],
                 ["session", "family", "07", "--store", store], ["session", "family", "0", "--store", store],
                 ["session", "family", "7", "--store", "relative"], ["session", "family", "7", "--store", store, "--output"],
                 ["session", "family", "7", "--store", store, "--output", "text"],
                 ["session", "family", "7", "--store", store, "--output", "json", "x"],
                 ["session", "family", "--help", "7"], ["session", "family", "7", "--output", "json", "--store", store]):
        p = run(plain, argv)
        check(p.returncode == 2 and p.stdout == b"" and p.stderr == SESSION_USAGE, f"{tag} session usage {argv[2:]}: {p.returncode} {p.stderr!r}")
    check(tree(store) == before, f"{tag} malformed input touched the store")

    # 3. Admission refuses every unsupported pair and shape before any write.
    cases = {
        "same workflow id": (PARENT, SAME_ID),
        "same bytes": (PARENT, PARENT),
        "three step child": (PARENT, CHILD_THREE),
        "branching child": (PARENT, CHILD_BRANCH),
        "cyclic child": (PARENT, CHILD_CYCLE),
        "literal entry child": (PARENT, CHILD_ENTRY_LIT),
        "four step parent": (PARENT_FOUR, CHILD_OK),
        "parent without literal": (PARENT_NOLIT, CHILD_OK),
        "empty parent literal": (PARENT_EMPTY, CHILD_OK),
        "not json": (b"not json", CHILD_OK),
        "empty file": (PARENT, b""),
    }
    for name, (pdoc, cdoc) in cases.items():
        store = new_store("admit")
        p = run_child(plain, store, 3, put_doc(pdoc), put_doc(cdoc))
        quiet_fail(p, 1, f"{tag} admission {name}")
        check(tree(store) == {}, f"{tag} admission {name} wrote to the store")
        p = read(plain, store, 3)
        check(p.returncode == 1 and p.stdout == b"" and p.stderr == SESSION_UNAVAILABLE, f"{tag} admission {name} left a readable run")
    store = new_store("missing")
    p = run_child(plain, store, 3, str(DOCS / "absent.json"), CHILD_F)
    quiet_fail(p, 1, f"{tag} missing authoring file")
    check(tree(store) == {}, f"{tag} missing authoring file wrote to the store")

    # 4. Sequential success. Exact bytes in JSON and text, repeated reads, resume and cancel of a settled run.
    store = new_store("ok")
    pj, pt = success_rows(7)
    p = run_child(plain, store, 7, PARENT_F, CHILD_F, "--max-steps", "6")
    check(p.returncode == 0 and p.stderr == b"" and pj.fullmatch(p.stdout) is not None, f"{tag} run-child success bytes {p.stdout!r} {p.stderr!r}")
    rev = rev_of(pj, p.stdout)
    SUCCESS_REV[tag] = rev
    check(rev is not None and rev > 3, f"{tag} success revision {rev}")
    first = p.stdout
    j1, j2 = read(plain, store, 7), read(plain, store, 7)
    t1, t2 = read(plain, store, 7, False), read(plain, store, 7, False)
    check(j1.returncode == 0 and j1.stdout == first and j2.stdout == first and j1.stderr == b"", f"{tag} repeated json read equals the run report")
    check(t1.returncode == 0 and pt.fullmatch(t1.stdout) is not None and t1.stdout == t2.stdout and t1.stderr == b"", f"{tag} repeated text read {t1.stdout!r}")
    check(same_view(j1.stdout, t1.stdout), f"{tag} text and json agree")
    check(b"seed" not in first and b"child-sink" not in first and CANARY.encode() not in first, f"{tag} success output leaks input bytes")
    settled = tree(store)
    p = resume(plain, store, 7)
    check(p.returncode == 0 and p.stdout == first, f"{tag} resume of a consumed family changes the report: {p.returncode} {p.stdout!r}")
    p = cancel(plain, store, 7)
    check(p.returncode == 1 and p.stdout == first, f"{tag} cancel of a succeeded family: {p.returncode}")
    check(tree(store) == settled, f"{tag} resume and cancel of a terminal family changed the store")
    p = run_child(plain, store, 7, PARENT_F, CHILD_F)
    quiet_fail(p, 1, f"{tag} repeated run id")
    check(b"stale" in p.stderr and tree(store) == settled, f"{tag} repeated run id was not refused cleanly {p.stderr!r}")
    check(leaks(store) == [], f"{tag} journal or receipt holds raw literals {leaks(store)}")
    modes = [stat.S_IMODE(os.lstat(os.path.join(b, n)).st_mode) for b, ds, fs in os.walk(store) for n in ds + fs]
    check(modes and all(m & 0o077 == 0 for m in modes), f"{tag} store holds group or world accessible entries")
    check(read(plain, store, 8).returncode == 1, f"{tag} an unknown run id is readable")
    st_status = run(plain, ["session", "status", "7", "--store", store])
    check(st_status.returncode == 1 and st_status.stdout == b"", f"{tag} a family answers session status")

    # A different child literal changes the sink the parent receives. The journal holds
    # only the digest of that sink, so the digest of each literal is searched for.
    store_o = new_store("other")
    p = run_child(plain, store_o, 7, PARENT_F, put_doc(CHILD_OTHER))
    check(p.returncode == 0 and json_rows(7, PDEF, sha(CHILD_OTHER), "consumed", "succeeded", ("2", "consumed", "succeeded")).fullmatch(p.stdout),
          f"{tag} different child literal run {p.stdout!r}")

    def journal_bytes(s):
        return b"".join(f.read_bytes() for f in jdir(s, 7).iterdir() if f.is_file())
    check(hashlib.sha256(b"child-sink").digest() in journal_bytes(store) and hashlib.sha256(b"other-sink-bytes").digest() not in journal_bytes(store),
          f"{tag} sink digest of the first child is not in its journal")
    check(hashlib.sha256(b"other-sink-bytes").digest() in journal_bytes(store_o) and hashlib.sha256(b"child-sink").digest() not in journal_bytes(store_o),
          f"{tag} a different child literal did not change the sink")
    # A pass-only child returns the projected input itself to the parent.
    store_p = new_store("pass")
    cp = put_doc(CHILD_PASS)
    p = run_child(plain, store_p, 7, PARENT_F, cp)
    check(p.returncode == 0 and json_rows(7, PDEF, sha(CHILD_PASS), "consumed", "succeeded", ("2", "consumed", "succeeded")).fullmatch(p.stdout),
          f"{tag} pass-only child {p.stdout!r}")
    check(hashlib.sha256(b"seed").digest() in journal_bytes(store_p), f"{tag} pass-only child did not return the projected input")

    # 5. Limits. Five units stop before the last step, six succeed, two stop before the child exists.
    store = new_store("five")
    p = run_child(plain, store, 5, PARENT_F, CHILD_F, "--max-steps", "5")
    five = json_rows(5, PDEF, CDEF, "consumed", "step_limit", ("2", "consumed", ("succeeded", None)))
    check(p.returncode == 1 and five.fullmatch(p.stdout) is not None, f"{tag} limit five {p.returncode} {p.stdout!r}")
    BASE_REV[tag] = rev_of(five, p.stdout)
    check(read(plain, store, 5).stdout == p.stdout, f"{tag} limit five read differs from the report")
    store = new_store("six")
    p = run_child(plain, store, 6, PARENT_F, CHILD_F, "--max-steps", "6")
    check(p.returncode == 0 and success_rows(6)[0].fullmatch(p.stdout) is not None and rev_of(success_rows(6)[0], p.stdout) == rev,
          f"{tag} limit six {p.returncode} {p.stdout!r}")
    store = new_store("two")
    p = run_child(plain, store, 3, PARENT_F, CHILD_F, "--max-steps", "2")
    two = json_rows(3, PDEF, CDEF, "reserved", "step_limit", ("2", "reserved", None))
    check(p.returncode == 1 and two.fullmatch(p.stdout) is not None, f"{tag} limit two {p.returncode} {p.stdout!r}")
    check(resume(plain, store, 3).stdout == p.stdout and resume(plain, store, 3).returncode == 1, f"{tag} a limited family continued on resume")
    store = new_store("one")
    p = run_child(plain, store, 1, PARENT_F, CHILD_F, "--max-steps", "1")
    check(p.returncode == 1 and first_row(p.stdout).get("terminal") == "step_limit", f"{tag} limit one {p.stdout!r}")
    store = new_store("max")
    p = run_child(plain, store, 9, PARENT_F, CHILD_F, "--max-steps", "256", "--deadline-ms", "86399000")
    check(p.returncode == 0 and success_rows(9)[0].fullmatch(p.stdout) is not None, f"{tag} maximum limits {p.returncode} {p.stdout!r}")

    # 6. A failed child fails the call and the last parent step never runs.
    store = new_store("fail")
    fdef = sha(CHILD_FAIL)
    p = run_child(plain, store, 8, PARENT_F, put_doc(CHILD_FAIL))
    failed = json_rows(8, PDEF, fdef, "consumed", "failed", ("2", "consumed", "failed"))
    check(p.returncode == 1 and failed.fullmatch(p.stdout) is not None, f"{tag} failed child {p.returncode} {p.stdout!r}")
    check(resume(plain, store, 8).stdout == p.stdout and read(plain, store, 8).stdout == p.stdout, f"{tag} failed child view is unstable")

    # 7. Singleton read. A version one run shows one root row and the status command still works.
    store = new_store("single")
    p = run(plain, ["workflow", "run", "--store", store, "--run-id", "9", PARENT_F])
    check(p.returncode == 0, f"{tag} singleton run {p.returncode} {p.stderr!r}")
    single_j = re.compile(e('{"rows":[{"sessionId":"9","role":"root","revision":"') + rb"(\d+)" + e('","digest":"') + rb"([0-9a-f]{64})"
                          + e('","definition":"') + rb"([0-9a-f]{64})" + e('","link":null,"terminal":"succeeded"}]}\n'))
    single_t = re.compile(e("root sessionId=9 revision=") + rb"(\d+)" + e(" digest=") + rb"([0-9a-f]{64})" + e(" definition=")
                          + rb"([0-9a-f]{64})" + e(" link=- terminal=succeeded\n"))
    sj, stx = read(plain, store, 9), read(plain, store, 9, False)
    check(sj.returncode == 0 and single_j.fullmatch(sj.stdout) is not None, f"{tag} singleton json {sj.stdout!r}")
    check(stx.returncode == 0 and single_t.fullmatch(stx.stdout) is not None and same_view(sj.stdout, stx.stdout), f"{tag} singleton text {stx.stdout!r}")
    check(read(plain, store, 9).stdout == sj.stdout and read(plain, store, 9, False).stdout == stx.stdout, f"{tag} singleton read is not repeatable")
    check(run(plain, ["session", "status", "9", "--store", store]).returncode == 0, f"{tag} session status of the singleton broke")
    p = resume(plain, store, 9)
    quiet_fail(p, 1, f"{tag} resume-child of a singleton")

    # 8. Private store and denied reads.
    for label, prep in (("mode", lambda s: os.chmod(s, 0o755)), ("missing", lambda s: shutil.rmtree(s))):
        store = new_store("priv")
        prep(store)
        p = run_child(plain, store, 4)
        quiet_fail(p, 1, f"{tag} {label} store run")
        if label == "mode":
            check(tree(store) == {}, f"{tag} an open store was written")
        p = read(plain, store, 4)
        check(p.returncode == 1 and p.stdout == b"", f"{tag} {label} store read")
    target = new_store("linktarget")
    link = WORK / f"link-{tag}"
    os.symlink(target, link)
    p = run_child(plain, str(link), 4)
    quiet_fail(p, 1, f"{tag} symlink store run")
    check(tree(target) == {}, f"{tag} the symlink target was written")
    # A foreign file system claim: a store given as a file.
    afile = WORK / f"afile-{tag}"
    afile.write_bytes(b"x")
    quiet_fail(run_child(plain, str(afile), 4), 1, f"{tag} file as store")

    # 9. Crash cuts at every supported host boundary, reopen in a new process, exact prefix and
    # no duplicate. The run charges one unit per cut-free path, so the final revision must equal
    # the uninterrupted one in this mode.
    cuts = [
        # crash point, read result after the crash, reads of the prefix as (link, terminal, child)
        ("after_create", ("none", None, None)),
        ("after_reserve", ("reserved", None, ("2", "reserved", None))),
        ("after_dispatch:1", ("started", None, ("2", "started", None))),
        ("after_result_sync:1", ("started", None, ("2", "started", None))),
        ("after_receipt_commit", ("consumed", None, ("2", "consumed", "succeeded"))),
    ]
    rid = 20
    for point, (link, term, child) in cuts:
        rid += 1
        store = new_store("cut")
        p = run_child(drv, store, rid, PARENT_F, CHILD_F, "--max-steps", "6", crash=point)
        check(p.returncode == 42 and p.stdout == b"", f"{tag} cut {point} exit {p.returncode} stdout {p.stdout!r}")
        j, t = read(plain, store, rid), read(plain, store, rid, False)
        pj_, pt_ = json_rows(rid, PDEF, CDEF, link, term, child), text_rows(rid, PDEF, CDEF, link, term, child)
        check(j.returncode == 0 and pj_.fullmatch(j.stdout) is not None, f"{tag} cut {point} prefix json {j.stdout!r}")
        check(t.returncode == 0 and pt_.fullmatch(t.stdout) is not None and same_view(j.stdout, t.stdout), f"{tag} cut {point} prefix text {t.stdout!r}")
        before = tree(store)
        check(read(plain, store, rid).stdout == j.stdout and tree(store) == before, f"{tag} cut {point} read is not pure")
        r1 = resume(plain, store, rid)
        want_j, want_t = success_rows(rid)
        check(r1.returncode == 0 and want_j.fullmatch(r1.stdout) is not None, f"{tag} cut {point} resume {r1.returncode} {r1.stdout!r} {r1.stderr!r}")
        check(rev_of(want_j, r1.stdout) == rev, f"{tag} cut {point} final revision {rev_of(want_j, r1.stdout)} differs from {rev}")
        check(read(plain, store, rid).stdout == r1.stdout and same_view(r1.stdout, read(plain, store, rid, False).stdout), f"{tag} cut {point} final read")
        done = tree(store)
        r2 = resume(plain, store, rid)
        check(r2.returncode == 0 and r2.stdout == r1.stdout and tree(store) == done, f"{tag} cut {point} second resume re-executed")
        check(leaks(store) == [], f"{tag} cut {point} leaked literals")

    # Initial receipt cut: the run exists with no confirmed read. Resume republishes from history.
    store = new_store("cut")
    p = run_child(drv, store, 30, crash="before_initial_receipt")
    check(p.returncode == 42 and p.stdout == b"", f"{tag} cut before_initial_receipt exit {p.returncode}")
    p = read(plain, store, 30)
    check(p.returncode == 1 and p.stdout == b"" and p.stderr == SESSION_UNAVAILABLE, f"{tag} an unpublished receipt is readable")
    p = resume(plain, store, 30)
    check(p.returncode == 0 and success_rows(30)[0].fullmatch(p.stdout) is not None and rev_of(success_rows(30)[0], p.stdout) == rev,
          f"{tag} cut before_initial_receipt resume {p.returncode} {p.stdout!r}")

    # Child dispatch is a dispatched job without confirmed settlement. It is never redispatched and
    # the family freezes without success. Replays are byte for byte equal and add no record.
    store = new_store("cut")
    p = run_child(drv, store, 31, crash="after_dispatch:2")
    check(p.returncode == 42, f"{tag} cut child dispatch exit {p.returncode}")
    pre = read(plain, store, 31)
    check(pre.returncode == 0 and json_rows(31, PDEF, CDEF, "started", None, ("2", "started", None)).fullmatch(pre.stdout) is not None,
          f"{tag} child dispatch prefix {pre.stdout!r}")
    r1 = resume(plain, store, 31)
    rows = [first_row(r1.stdout)]
    check(r1.returncode == 1 and rows[0].get("terminal") in ("ambiguous", "internal") and rows[0].get("link") == "started",
          f"{tag} an orphaned child job did not freeze: {r1.returncode} {r1.stdout!r}")
    frozen = tree(store)
    r2, r3 = resume(plain, store, 31), cancel(plain, store, 31)
    check(r2.stdout == r1.stdout and r3.stdout == r1.stdout and tree(store) == frozen, f"{tag} a frozen family changed on replay")

    # Child settlement cut. The child has two jobs, so its sink settles at the second
    # After_Result_Sync hit. The result is durable and the next process consumes it
    # without running the child again.
    store = new_store("cut")
    p = run_child(drv, store, 32, crash="after_result_sync:2")
    check(p.returncode == 42 and p.stdout == b"", f"{tag} cut child settlement exit {p.returncode}")
    pre = read(plain, store, 32)
    check(pre.returncode == 0 and json_rows(32, PDEF, CDEF, ("started", "settled"), None, ("2", ("started", "settled"), ("succeeded", None))).fullmatch(pre.stdout) is not None,
          f"{tag} child settlement prefix {pre.stdout!r}")
    p = resume(plain, store, 32)
    check(p.returncode == 0 and rev_of(success_rows(32)[0], p.stdout) == rev, f"{tag} cut child settlement resume {p.returncode} {p.stdout!r}")

    # One-use. The point after the last real hit never fires, so the run completes normally.
    # Reserve, publication and creation happen once. Dispatch fires for the child Start and
    # the child's two jobs. Settlement fires for the child's two jobs.
    for point in ("after_reserve:2", "after_dispatch:4", "after_result_sync:3", "after_receipt_commit:2", "after_create:2"):
        rid += 1
        store = new_store("once")
        p = run_child(drv, store, rid, crash=point)
        check(p.returncode == 0 and success_rows(rid)[0].fullmatch(p.stdout) is not None and rev_of(success_rows(rid)[0], p.stdout) == rev,
              f"{tag} {point} was hit more often than once: {p.returncode}")
    # The plain binary has no switch at all.
    store = new_store("noswitch")
    p = run(plain, family_args("run-child", store, 33, PARENT_F, CHILD_F), crash="after_reserve", extra={"RH_PAUSE_POINT": "after_create", "RH_FAKE_NOW": "exact"})
    check(p.returncode == 0 and success_rows(33)[0].fullmatch(p.stdout) is not None, f"{tag} the shipped binary honours a test switch {p.returncode}")
    # The driver build without a switch equals the shipped build.
    store = new_store("driverplain")
    p = run_child(drv, store, 34)
    check(p.returncode == 0 and rev_of(success_rows(34)[0], p.stdout) == rev, f"{tag} the driver build differs without a switch")

    # Limit across a restart. The reopened run keeps the original budget and charges.
    store = new_store("cutfive")
    p = run_child(drv, store, 35, PARENT_F, CHILD_F, "--max-steps", "5", crash="after_reserve")
    check(p.returncode == 42, f"{tag} cut with limit five exit {p.returncode}")
    p = resume(plain, store, 35)
    five35 = json_rows(35, PDEF, CDEF, "consumed", "step_limit", ("2", "consumed", ("succeeded", None)))
    check(p.returncode == 1 and five35.fullmatch(p.stdout) is not None and rev_of(five35, p.stdout) == BASE_REV[tag], f"{tag} limit five after restart {p.returncode} {p.stdout!r}")

    # 10. Authoring files are never read again.
    store = new_store("authoring")
    pa, ca = put_doc(PARENT), put_doc(CHILD_OK)
    p = run_child(drv, store, 36, pa, ca, crash="after_dispatch:1")
    check(p.returncode == 42, f"{tag} authoring cut exit {p.returncode}")
    Path(pa).write_bytes(PARENT_FOUR)
    os.unlink(ca)
    p = resume(plain, store, 36)
    check(p.returncode == 0 and success_rows(36)[0].fullmatch(p.stdout) is not None and rev_of(success_rows(36)[0], p.stdout) == rev,
          f"{tag} resume read changed authoring files {p.returncode} {p.stdout!r}")

    # 11. Cancel cuts. A cancel after a reservation freezes both members and no later success exists.
    store = new_store("cancel")
    p = run_child(drv, store, 40, crash="after_reserve")
    check(p.returncode == 42, f"{tag} cancel setup exit {p.returncode}")
    p = cancel(plain, store, 40)
    cj = json_rows(40, PDEF, CDEF, "reserved", "cancelled", ("2", "reserved", None))
    check(p.returncode == 0 and cj.fullmatch(p.stdout) is not None, f"{tag} cancel-child {p.returncode} {p.stdout!r} {p.stderr!r}")
    frozen, cancelled = tree(store), p.stdout
    for what, q in (("resume", resume(plain, store, 40)), ("cancel", cancel(plain, store, 40))):
        check(q.stdout == cancelled and q.returncode == (130 if what == "resume" else 0), f"{tag} {what} after cancel {q.returncode} {q.stdout!r}")
    check(read(plain, store, 40).stdout == cancelled and tree(store) == frozen, f"{tag} a cancelled family changed")
    quiet_fail(run_child(plain, store, 40), 1, f"{tag} run-child over a cancelled id")

    # Race. One claimant holds the store while paused. A second resume is busy, a cancel is a
    # request only, and the held run then stops from the committed marker.
    store = new_store("race")
    p = subprocess.Popen([drv, *family_args("run-child", store, 41, PARENT_F, CHILD_F)], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, env=dict(ENV, RH_PAUSE_POINT="after_create"), cwd=CWD)
    procs.append(p)
    stopped = False
    deadline = time.time() + 30
    while time.time() < deadline and not stopped:
        pid, status = os.waitpid(p.pid, os.WUNTRACED | os.WNOHANG)
        stopped = pid == p.pid and os.WIFSTOPPED(status) and os.WSTOPSIG(status) == signal.SIGSTOP
        if not stopped and pid == p.pid:
            break
        if not stopped:
            time.sleep(0.01)
    check(stopped, f"{tag} the first claimant did not pause")
    if stopped:
        held = (jdir(store, 41) / "journal").read_bytes()
        b = resume(plain, store, 41)
        quiet_fail(b, 1, f"{tag} a second claimant while held")
        pending = cancel(plain, store, 41)
        check(pending.returncode == 1 and pending.stdout == b'{"cancel":"requested"}\n', f"{tag} busy cancel {pending.returncode} {pending.stdout!r}")
        check((jdir(store, 41) / "journal").read_bytes() == held, f"{tag} a second claimant changed the journal")
        os.kill(p.pid, signal.SIGCONT)
        out, err = p.communicate(timeout=60)
        OUTPUTS.append(out + err)
        raced = json_rows(41, PDEF, CDEF, "none", "cancelled")
        check(p.returncode == 130 and raced.fullmatch(out) is not None, f"{tag} the held run after the cancel marker {p.returncode} {out!r}")
        check(read(plain, store, 41).stdout == out, f"{tag} raced read differs from the report")
    else:
        p.kill()
        p.communicate()

    # Deadline across a restart. The original absolute expiry applies to both members.
    store = new_store("deadline")
    p = run_child(drv, store, 42, PARENT_F, CHILD_F, "--deadline-ms", "1000", crash="after_reserve")
    check(p.returncode == 42, f"{tag} deadline setup exit {p.returncode}")
    time.sleep(1.3)
    p = resume(plain, store, 42)
    dj = json_rows(42, PDEF, CDEF, "reserved", "timeout", ("2", "reserved", None))
    check(p.returncode == 124 and dj.fullmatch(p.stdout) is not None, f"{tag} deadline after restart {p.returncode} {p.stdout!r}")
    check(resume(plain, store, 42).stdout == p.stdout, f"{tag} a timed out family is not frozen")

    # 12. Tamper. Each damaged input stops reads and resume, changes nothing and heals when restored.
    store = new_store("tamper")
    other = new_store("tamper-other")
    for s, rid_ in ((store, 50), (other, 51)):
        check(run_child(drv, s, rid_, crash="after_reserve").returncode == 42, f"{tag} tamper setup {rid_}")
    rid = 50
    journal = jdir(store, rid) / "journal"
    host = hdir(store, rid)
    good_rows = read(plain, store, rid).stdout
    check(json_rows(rid, PDEF, CDEF, "reserved", None, ("2", "reserved", None)).fullmatch(good_rows) is not None, f"{tag} tamper baseline")
    saved = {n: (host / n).read_bytes() for n in ("source", "child", "input", "fbind", "frcpt")}
    saved["journal"] = journal.read_bytes()
    files = {"source": host / "source", "child": host / "child", "input": host / "input", "fbind": host / "fbind",
             "frcpt": host / "frcpt", "journal": journal}

    def restore():
        for n, path in files.items():
            if path.is_symlink() or not path.exists():
                if path.is_symlink():
                    path.unlink()
                fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                os.close(fd)
            os.chmod(path, 0o600)
            path.write_bytes(saved[n])

    def damaged(label, mutate, read_fails=True, resume_fails=True):
        """A damaged input stops the read. Resume refuses too, except for a damaged receipt,
        which only the owning resume path may republish from validated history."""
        mutate()
        snap = tree(store)
        r = read(plain, store, rid)
        if read_fails:
            check(r.returncode == 1 and r.stdout == b"" and r.stderr == SESSION_UNAVAILABLE, f"{tag} tamper {label}: read {r.returncode} {r.stdout!r} {r.stderr!r}")
        if resume_fails:
            q = resume(plain, store, rid)
            quiet_fail(q, 1, f"{tag} tamper {label}: resume")
        check(tree(store) == snap, f"{tag} tamper {label}: a refused call changed the store")
        restore()

    for name in ("source", "child", "input", "fbind"):
        damaged(f"flip {name}", lambda n=name: flip(files[n]), read_fails=(name in ("fbind",)))
    damaged("flip journal tail", lambda: flip(journal))
    damaged("flip journal head", lambda: flip(journal, 0))
    damaged("truncate journal", lambda: journal.write_bytes(journal.read_bytes()[:-1]))
    damaged("empty journal", lambda: journal.write_bytes(b""))
    damaged("trailing journal byte", lambda: journal.write_bytes(journal.read_bytes() + b"\0"))
    damaged("missing fbind", lambda: os.unlink(files["fbind"]))
    damaged("missing child file", lambda: os.unlink(files["child"]), read_fails=False)
    damaged("missing journal", lambda: os.unlink(journal))
    damaged("denied journal", lambda: os.chmod(journal, 0o000))
    damaged("denied fbind", lambda: os.chmod(files["fbind"], 0o000))
    damaged("swapped journal", lambda: journal.write_bytes((jdir(other, 51) / "journal").read_bytes()))

    def link_journal():
        copy = WORK / f"jcopy-{tag}"
        copy.write_bytes(saved["journal"])
        os.unlink(journal)
        os.symlink(copy, journal)
    damaged("symlinked journal", link_journal)

    def link_receipt():
        copy = WORK / f"rcopy-{tag}"
        copy.write_bytes(saved["frcpt"])
        os.unlink(host / "frcpt")
        os.symlink(copy, host / "frcpt")
    damaged("symlinked receipt", link_receipt, resume_fails=False)
    damaged("flipped receipt", lambda: flip(host / "frcpt"), resume_fails=False)
    damaged("missing receipt", lambda: os.unlink(host / "frcpt"), resume_fails=False)
    damaged("other run receipt", lambda: (host / "frcpt").write_bytes((hdir(other, 51) / "frcpt").read_bytes()), resume_fails=False)
    # Altered input of the other run swapped under this binding.
    damaged("other run binding", lambda: files["fbind"].write_bytes((hdir(other, 51) / "fbind").read_bytes()))
    os.chmod(store, 0o755)
    r = read(plain, store, rid)
    check(r.returncode == 1 and r.stdout == b"", f"{tag} an open store root is readable")
    check(resume(plain, store, rid).returncode == 1, f"{tag} an open store root resumes")
    os.chmod(store, 0o700)
    check(read(plain, store, rid).stdout == good_rows, f"{tag} the healed store no longer reads")
    # A copied store is another identity.
    copy = WORK / f"copy-{tag}"
    shutil.copytree(store, copy, symlinks=True)
    os.chmod(copy, 0o700)
    q = resume(plain, str(copy), rid)
    quiet_fail(q, 1, f"{tag} resume of a copied store")
    check(read(plain, str(copy), rid).returncode == 1, f"{tag} a copied store reads")
    # A swapped host binding between two runs of one store is refused by id.
    r = run_child(plain, store, rid)
    quiet_fail(r, 1, f"{tag} rerun over a pending id")
    # Stale receipt, then republication from validated history.
    stale = (host / "frcpt").read_bytes()
    q = resume(plain, store, rid)
    check(q.returncode == 0 and success_rows(rid)[0].fullmatch(q.stdout) is not None and rev_of(success_rows(rid)[0], q.stdout) == rev, f"{tag} tamper resume to the end {q.returncode}")
    (host / "frcpt").write_bytes(stale)
    snap = tree(store)
    r = read(plain, store, rid)
    check(r.returncode == 1 and r.stdout == b"" and tree(store) == snap, f"{tag} a stale receipt is readable")
    q = resume(plain, store, rid)
    check(q.returncode == 0 and success_rows(rid)[0].fullmatch(q.stdout) is not None, f"{tag} republication after a stale receipt {q.returncode} {q.stdout!r}")
    check(read(plain, store, rid).stdout == q.stdout, f"{tag} republished receipt does not read")
    check(leaks(store) == [], f"{tag} tamper store leaked literals")


for mode, plain, drv in MODES:
    mode_checks(mode, plain, drv)

if len(MODES) > 1:
    check(SUCCESS_REV["none"] == SUCCESS_REV["speed"] and BASE_REV["none"] == BASE_REV["speed"],
          f"debug and optimized revisions differ {SUCCESS_REV} {BASE_REV}")
check(not any(CANARY.encode() in blob for blob in OUTPUTS), "the environment canary reached an output")
check(os.listdir(HOME) == [] and os.listdir(CWD) == [], "a command wrote HOME or the working directory")
for p in procs:
    if p.poll() is None:
        p.kill()
        p.communicate()
        check(False, "a fixture process was left running")

if RUN is None:
    shutil.rmtree(WORK, ignore_errors=True)
if failures:
    print(f"{len(failures)} of {checked} run-family check(s) failed", file=sys.stderr)
    sys.exit(1)
print(f"run-family checks passed: {checked}")
