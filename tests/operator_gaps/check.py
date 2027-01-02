#!/usr/bin/env python3
"""Gate for the direct `workflow import` and `workflow export` commands.

Run by `mise run verify:operator-gaps` with the speed binary as the argument. It
reuses the run directory, process, proof and fixture helpers of the definition
edit gate. Expected values are written here or computed from the input, never
taken from a second run of the product.
"""
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
from contextlib import ExitStack
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

_spec = importlib.util.spec_from_file_location(
    "definition_edit_gate", Path(__file__).resolve().parents[1] / "definition_edits" / "check.py")
edits = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(edits)

ROOT, RUN, require, run = edits.ROOT, edits.RUN, edits.require, edits.run
REPLAY = "tests/operator_gaps/replay"
WITNESSES = ("create", "overwrite", "mixed", "refusal_atomic", "interrupted", "protected")
CUTS = ("apply-before-begin-v1", "apply-between-items-v1", "import-between-parts-v1",
        "apply-before-commit-v1", "apply-after-commit-v1")
REMOVED = ("--workflow-definition-dir", "--session-store", "--mutable", "--exclude-mutable")


# -- static, unit and model gates -------------------------------------------

def boundaries():
    run("deps-pure", ["python", "-B", edits.DEPS, "odin/workflowcli", "--forbid", "odin/catalog", "--forbid",
                      "odin/cmd", "--forbid", "vendor"])
    run("deps-catalog", ["python", "-B", edits.DEPS, "odin/catalog", "--require", "odin/workflowcli", "--forbid",
                         "odin/cmd", "--forbid", "odin/runhost"])
    run("deps-replay", ["python", "-B", edits.DEPS, REPLAY, "--require", "odin/workflowcli", "--forbid",
                        "odin/catalog", "--forbid", "odin/cmd"])


def unit():
    catalog = ",".join("catalog." + n for n in (
        "import_batch_mixes_new_and_overwritten_atomically",
        "import_batch_refusals_write_nothing",
        "import_batch_allocation_failure_writes_nothing"))
    for mode in check_modes.select(("none", "speed")):
        for package, names, count in (("tests/operator_gaps/unit", "", 5), ("odin/catalog", catalog, 3)):
            label = f"unit-{Path(package).name}-{mode}"
            cmd = ["odin", "test", package, "-vet", f"-o:{mode}", *edits.MEMORY, f"-out:{RUN}/{label}"]
            if names:
                cmd.append(f"-define:ODIN_TEST_NAMES={names}")
            require(f"Finished {count} tests" in run(label, cmd), f"{label} did not run exactly {count} tests")


def model():
    spec = "odin/workflowcli/transfer.qnt"
    traces = RUN / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", spec])
    run("quint-witnesses", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                            "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=12",
                            "--seed=12345", "--backend", "rust", "--verbosity=1"])
    named = [traces / f"{w}_run.itf.json" for w in WITNESSES]
    require(all(p.is_file() for p in named) and len(list(traces.glob("*.itf.json"))) == len(named),
            "the witness traces are not exactly the named set")
    replay = RUN / "replay"
    run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *named])
    return named


def mutants(named):
    """Each mutant edits a private copy, so the checkout source never changes."""
    cases = (
        ("overwrite", "if !overwrite {", "if false && !overwrite {", "refusal_atomic"),
        ("claim", "!f.user_owned || f.claimed", "!f.user_owned", "protected"),
        ("repeat", "if f.repeated {", "if false && f.repeated {", "protected"),
        ("first", "for f, i in facts {\n\t\to := import_outcome", "for f, i in facts[:1] {\n\t\to := import_outcome",
         "refusal_atomic"),
    )
    faults = fault_controls.wanted("verify:operator-gaps", [
        (name, "odin/workflowcli/transfer.odin", old) for name, old, *_ in cases
    ])
    for name, clean, broken, witness in cases if faults else ():
        copy = RUN / f"mutant-{name}"
        for part in ("odin/workflowcli", REPLAY):
            shutil.copytree(ROOT / part, copy / part, ignore=shutil.ignore_patterns("proofs", "*_test.odin"))
        target = copy / "odin/workflowcli/transfer.odin"
        text = target.read_text()
        require(text.count(clean) == 1, f"mutant {name} does not select exactly one site")
        target.write_text(text.replace(clean, broken))
        exe = RUN / f"replay-{name}"
        run(f"build-{name}", ["odin", "build", copy / REPLAY, *check_modes.plain(), f"-out:{exe}"])
        out = run(f"mutant-{name}", [exe, named[WITNESSES.index(witness)]], expect=(1,))
        require("STATE_MISMATCH" in out, f"mutant {name} did not diverge")


# -- processes --------------------------------------------------------------

def fixture(binary, stack, init=True):
    f = edits.Fixture(binary, None, stack)
    if init:
        f.call("catalog", "init")
    return f


def wf(f, *args, expect=0, error=None, binary=None):
    """One direct command. A refusal prints nothing and names exactly error."""
    p = subprocess.run([binary or f.binary, "workflow", *args], cwd=f.job / "cwd", env=f.env, pass_fds=f.fds,
                       stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
    require(p.returncode == expect, f"{args[:3]} exit {p.returncode} want {expect}: {p.stderr[:600]!r}")
    if expect:
        require(p.stdout == b"", f"{args[:3]} printed output on refusal")
    if error is not None:
        require(p.stderr == error.encode() + b"\n", f"{args[:3]} stderr {p.stderr[:600]!r} want {error!r}")
    return p.stdout


def closed_stdout(f, *args):
    reader, writer = os.pipe()
    os.close(reader)
    try:
        p = subprocess.run([f.binary, "workflow", *args], cwd=f.job / "cwd", env=f.env, pass_fds=f.fds,
                           stdin=subprocess.DEVNULL, stdout=writer, stderr=subprocess.PIPE, timeout=60)
    finally:
        os.close(writer)
    require(p.returncode == 1, f"{args} closed stdout exit {p.returncode}: {p.stderr[:600]!r}")


def document(ident, text="one"):
    return edits.document(ident, text)


def put(f, name, data):
    path = f.job / "cwd" / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return path


def seed(f, *idents):
    for ident in idents:
        put(f, f"seed/{ident}.json", document(ident))
        wf(f, "import", f"seed/{ident}.json")


def compact_text(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True, ensure_ascii=False)


def pretty_text(value):
    return json.dumps(value, indent=2, sort_keys=True, ensure_ascii=False)


def reply(value):
    return (compact_text(value) + "\n").encode()


def mode_of(path):
    return stat.S_IMODE(os.lstat(path).st_mode)


def export_case(binary, stack):
    f = fixture(binary, stack)
    text = 'caf\u00e9 "quoted"\n'
    a = document("daily", text)
    put(f, "daily.json", a)
    require(wf(f, "import", "daily.json") == b"daily\n", "import text")
    parsed = json.loads(a)
    cwd = str(f.job / "cwd")
    before = f.state()
    require(wf(f, "export", "daily") == (pretty_text(parsed) + "\n").encode(), "export text")
    require(wf(f, "export", "daily", "--compact") == (compact_text(parsed) + "\n").encode(), "export compact")
    require(wf(f, "export", "daily", "--output", "json") == reply({"definition": parsed, "id": "daily"}),
            "export json")

    target = f.job / "cwd" / "out" / "deep" / "daily.json"
    printed = cwd + "/out/deep/daily.json"
    require(wf(f, "export", "daily", "--file", "out/deep/daily.json") == (printed + "\n").encode(), "file reply")
    require(target.read_bytes() == pretty_text(parsed).encode(), "file content")
    require(mode_of(target) == 0o600, f"file mode {mode_of(target):o}")
    target.chmod(0o640)
    require(wf(f, "export", "daily", "--file", "out/deep/daily.json", "--compact", "--output", "json")
            == reply({"file": printed, "id": "daily"}), "file json reply")
    require(target.read_bytes() == compact_text(parsed).encode() and mode_of(target) == 0o640, "file replacement")
    require(os.listdir(target.parent) == ["daily.json"], "a stage file was left behind")

    bundle = f.job / "cwd" / "bundle"
    require(wf(f, "export", "daily", "--dir", "bundle", "--output", "json")
            == reply({"dir": cwd + "/bundle", "files": ["workflow.json"], "id": "daily"}), "dir reply")
    require(mode_of(bundle) == 0o700 and os.listdir(bundle) == ["workflow.json"], "bundle shape")
    require((bundle / "workflow.json").read_bytes() == pretty_text(parsed).encode(), "bundle content")
    wf(f, "export", "daily", "--dir", "bundle", "--compact", expect=1, error="export destination already exists")
    require((bundle / "workflow.json").read_bytes() == pretty_text(parsed).encode(), "bundle was replaced")

    wf(f, "export", "absent", expect=1, error="unknown workflow 'absent'")
    wf(f, "export", "daily", "--scope", "user", expect=1, error="unknown workflow 'daily'")
    wf(f, "export", "absent", "--file", "no/file.json", expect=1, error="unknown workflow 'absent'")
    require(not (f.job / "cwd" / "no").exists(), "a refused export created a directory")
    closed_stdout(f, "export", "daily")
    require(f.state() == before, "an export wrote catalog state")

    f.call("deactivate", "daily")
    before = f.state()
    require(json.loads(wf(f, "export", "daily")) == parsed, "a deactivated workflow did not export")
    require(f.state() == before, "an export wrote catalog state")


def round_trip(binary, stack):
    f, g = fixture(binary, stack), fixture(binary, stack)
    seed(f, "alpha", "beta")
    paths = []
    for ident in ("alpha", "beta"):
        wf(f, "export", ident, "--dir", f"out-{ident}")
        paths.append(str(f.job / "cwd" / f"out-{ident}"))
    got = wf(g, "import", *paths, "--output", "json")
    digests = [hashlib.sha256((Path(p) / "workflow.json").read_bytes()).hexdigest() for p in paths]
    require(got == reply({"count": 2, "imported": [
        {"digest": digests[0], "id": "alpha", "revision": 1},
        {"digest": digests[1], "id": "beta", "revision": 1}]}), f"round trip reply {got!r}")
    for ident in ("alpha", "beta"):
        require(wf(g, "show", ident) == wf(f, "show", ident), f"{ident} differs after the round trip")


def sources(binary, stack):
    f = fixture(binary, stack)
    put(f, "x1.json", document("x1"))
    put(f, "x2/workflow.json", document("x2"))
    put(f, "mix/a-bundle/workflow.json", document("c3"))
    put(f, "mix/b.JSON", document("d4"))
    put(f, "mix/notes.txt", b"ignored")
    put(f, "mix/empty/readme.md", b"ignored")
    require(wf(f, "import", "x1.json", "x2", "mix") == b"x1\nx2\nc3\nd4\n", "source order")
    put(f, "bare/notes.txt", b"ignored")
    wf(f, "import", "bare", expect=1, error=f"no workflow files or bundles found in '{f.job}/cwd/bare'")


def overwrite(binary, stack):
    f = fixture(binary, stack)
    first, second = document("daily", "one"), document("daily", "two")
    put(f, "one.json", first)
    put(f, "two.json", second)
    wf(f, "import", "one.json")
    before = f.state()
    wf(f, "import", "two.json", expect=1, error="workflow 'daily' already exists")
    require(f.state() == before, "a refused import wrote state")
    got = json.loads(wf(f, "import", "two.json", "--overwrite", "--output", "json"))
    require(got["imported"][0]["revision"] == 2, f"overwrite {got}")
    require(json.loads(wf(f, "show", "daily")) == json.loads(second), "overwrite content")
    versions = json.loads(f.call("versions", "daily", "--output", "json"))["snapshots"]
    require(len(versions) == 2, f"versions {versions}")
    wf(f, "restore", "daily", "1", "--yes")
    require(json.loads(wf(f, "show", "daily")) == json.loads(first), "restore after overwrite")

    f.call("deactivate", "daily")
    wf(f, "import", "two.json", "--overwrite")
    require(json.loads(wf(f, "show", "daily", "--output", "json"))["active"] is False,
            "overwrite changed the activation state")


def refusals(binary, stack):
    f = fixture(binary, stack)
    seed(f, "taken", "claimed", "foreign", "gone")
    wf(f, "delete", "gone")
    with sqlite3.connect(f.job / "store" / "catalog.sqlite") as con:
        con.execute("UPDATE heads SET claim=1 WHERE id='claimed'")
        con.execute("UPDATE heads SET ownership=0 WHERE id='foreign'")
    con.close()
    here = f"{f.job}/cwd"
    put(f, "new.json", document("fresh"))
    for ident in ("taken", "claimed", "foreign", "gone", "fresh"):
        put(f, f"{ident}.json", document(ident, "again"))
    put(f, "broken.json", b"{")
    put(f, "shape.json", b'{"id":"zz"}')
    put(f, "wf.yaml", b"id: zz\n")
    put(f, "extra/workflow.json", document("zz"))
    put(f, "extra/notes.txt", b"n")
    nine = []
    for i in range(8):
        put(f, f"n{i}.json", document(f"n{i}"))
        nine.append(f"n{i}.json")
    big = []
    for i in range(5):
        put(f, f"big{i}.json", document(f"big{i}") + b" " * 900_000)
        big.append(f"big{i}.json")
    before = f.state()
    conflict = "ownership conflict: workflow '%s' is not user-owned"
    cases = (
        (("new.json", "taken.json"), "workflow 'taken' already exists"),
        (("new.json", "fresh.json"), "workflow 'fresh' already exists"),
        (("new.json", "fresh.json", "--overwrite"), "workflow 'fresh' already exists"),
        (("new.json", "claimed.json"), conflict % "claimed"),
        (("new.json", "claimed.json", "--overwrite"), conflict % "claimed"),
        (("new.json", "foreign.json"), conflict % "foreign"),
        (("new.json", "foreign.json", "--overwrite"), conflict % "foreign"),
        (("new.json", "gone.json"), "workflow 'gone' was deleted and cannot be imported"),
        (("new.json", "gone.json", "--overwrite"), "workflow 'gone' was deleted and cannot be imported"),
        (("new.json", "broken.json"), f"failed importing '{here}/broken.json': invalid workflow definition"),
        (("new.json", "wf.yaml"), f"failed importing '{here}/wf.yaml': only JSON workflow definitions are supported"),
        (("new.json", "extra"), f"failed importing '{here}/extra': the catalog cannot store 'notes.txt'"),
        (("new.json", *nine), "workflow import accepts at most 8 workflows in one batch"),
        (("new.json", *big), "workflow import accepts at most 4 MiB in one batch"),
        (("new.json", "absent.json"), f"cannot inspect '{here}/absent.json'"),
    )
    for args, message in cases:
        wf(f, "import", *args, expect=1, error=message)
        require(f.state() == before, f"refused import {args[:3]} wrote state")
    # Valid JSON that is not a workflow is refused by the compiler with its code.
    p = subprocess.run([f.binary, "workflow", "import", "new.json", "shape.json"], cwd=f.job / "cwd", env=f.env,
                       pass_fds=f.fds, stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
    prefix = f"failed importing '{here}/shape.json': workflow validation failed: "
    require(p.returncode == 1 and p.stdout == b"" and re.fullmatch(re.escape(prefix) + r"[A-Z][A-Za-z_]+\n",
            p.stderr.decode()) is not None, f"shape refusal {p.returncode} {p.stderr[:600]!r}")
    require(f.state() == before, "a refused shape wrote state")


def path_safety(binary, stack):
    f = fixture(binary, stack)
    seed(f, "daily")
    cwd = f.job / "cwd"
    here = str(cwd)
    outside = f.job / "home"
    sentinel = put(f, "../home/sentinel.json", document("sentinel"))
    original = sentinel.read_bytes()
    os.symlink(sentinel, cwd / "link.json")
    os.symlink(outside, cwd / "linkdir")
    (cwd / "scan").mkdir()
    put(f, "scan/ok.json", document("ok"))
    os.symlink(sentinel, cwd / "scan" / "z.json")
    (cwd / "linked-bundle").mkdir()
    os.symlink(sentinel, cwd / "linked-bundle" / "workflow.json")
    os.mkfifo(cwd / "pipe")
    before = f.state()
    for args, message in (
            (("link.json",), f"import path must not be a symlink: {here}/link.json"),
            (("linkdir/sentinel.json",), f"cannot inspect '{here}/linkdir/sentinel.json'"),
            (("scan",), f"import directory contains symlink: {here}/scan/z.json"),
            (("linked-bundle",), f"import directory contains symlink: {here}/linked-bundle/workflow.json"),
            (("../home/sentinel.json",), "cannot inspect '../home/sentinel.json'"),
            (("pipe",), f"import path is neither a file nor a directory: {here}/pipe")):
        wf(f, "import", *args, expect=1, error=message)
    require(f.state() == before, "a refused path wrote state")

    (cwd / "open").mkdir()
    (cwd / "open").chmod(0o755)
    store, config = f.job / "store", f.job / "config"
    listing = lambda: {str(p): sorted(os.listdir(p)) for p in (store, config, outside)}
    held = listing()
    for args, message in (
            (("--file", "link.json"), "unsafe export target"),
            (("--file", "linkdir/sentinel.json"), "invalid export destination"),
            (("--file", "linkdir/new.json"), "invalid export destination"),
            (("--dir", "linkdir"), "invalid export destination"),
            (("--file", "../home/sentinel.json"), "invalid export destination"),
            (("--dir", "../home"), "invalid export destination"),
            (("--dir", "open"), "export directory must be private"),
            (("--file", "scan"), "unsafe export target"),
            (("--file", str(store / "x.json")), "invalid export destination"),
            (("--file", str(store / "sub" / "x.json")), "invalid export destination"),
            (("--file", str(config / "x.json")), "invalid export destination"),
            (("--dir", str(store)), "invalid export destination"),
            (("--dir", str(config)), "invalid export destination")):
        wf(f, "export", "daily", *args, expect=1, error=message)
    require(listing() == held, "a refused export created an entry")
    require(sentinel.read_bytes() == original and (cwd / "link.json").is_symlink(), "a link target changed")
    require(os.listdir(cwd / "open") == [], "a public directory was written")


def interrupted(binary, probe, stack):
    for point in ("control", *CUTS):
        f = fixture(binary, stack)
        seed(f, "keep")
        put(f, "n1.json", document("n1"))
        put(f, "n2.json", document("n2"))
        put(f, "keep.json", document("keep", "two"))
        args = ["import", "n1.json", "keep.json", "n2.json", "--overwrite"]
        old = f.state()
        if point == "control":
            wf(f, *args)
        else:
            cut(f, probe, args, point, stack)
            observed = f.state()
            for _ in range(2):
                wf(f, "list")
                require(f.state() == observed, f"{point} reopen changed the store")
            if point != "apply-after-commit-v1":
                require(observed == old, f"{point} left a partial import")
                wf(f, *args)
        require(f.state() != old, f"{point} did not change the store")
        require(wf(f, "list") == b"keep\nn1\nn2\n", f"{point} heads")
        require(json.loads(wf(f, "show", "keep")) == json.loads(document("keep", "two")), f"{point} overwrite")
        require(json.loads(wf(f, "show", "keep", "--output", "json"))["revision"] == 2, f"{point} revision")


def cut(f, probe, args, point, stack):
    """Stop the probe build at one durability point and kill it there."""
    sr, sw = os.pipe()
    cr, cw = os.pipe()
    for fd in (sr, sw, cr, cw):
        stack.callback(os.close, fd)
    safe = tuple(fcntl.fcntl(fd, fcntl.F_DUPFD, 20) for fd in f.fds)
    sw2, cr2 = (fcntl.fcntl(fd, fcntl.F_DUPFD, 10) for fd in (sw, cr))
    for fd in (*safe, sw2, cr2):
        stack.callback(os.close, fd)
        os.set_inheritable(fd, True)
    env = dict(f.env, NOKO_CATALOG_DURABILITY_TEST=point)
    edits.fd_env(env, safe)

    def setup():
        os.dup2(sw2, 3)
        os.dup2(cr2, 4)

    child = subprocess.Popen([probe, "workflow", *args], cwd=f.job / "cwd", env=env, close_fds=False,
                             preexec_fn=setup, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE)
    try:
        os.write(cw, b"NOKODUR1")
        require(select.select([sr], [], [], 30)[0], f"{point} was not reached")
        require(os.read(sr, 2) == b"D\n", f"{point} signal")
        child.kill()
        out, _ = child.communicate(timeout=30)
        require(child.returncode == -signal.SIGKILL and out == b"", f"{point} kill {child.returncode} {out!r}")
    finally:
        if child.poll() is None:
            child.kill()
            child.communicate(timeout=30)


def export_failure(binary, stack):
    f = fixture(binary, stack)
    seed(f, "daily")
    target = put(f, "locked/daily.json", b"old bytes")
    target.parent.chmod(0o500)
    try:
        wf(f, "export", "daily", "--file", "locked/daily.json", expect=1, error="export publication failed")
        require(target.read_bytes() == b"old bytes" and os.listdir(target.parent) == ["daily.json"],
                "a failed export changed the target")
    finally:
        target.parent.chmod(0o700)
    stale = put(f, "locked/.noko-export-0123456789abcdef", b"stale")
    wf(f, "export", "daily", "--file", "locked/daily.json")
    require(json.loads(target.read_bytes()) == json.loads(document("daily")), "retry content")
    require(stale.read_bytes() == b"stale", "a stale stage file was touched")

    put(f, "later.json", document("later"))
    closed_stdout(f, "import", "later.json")
    require(wf(f, "list") == b"daily\nlater\n", "the published import did not stay")


def usage(binary):
    """No catalog is configured, so a refusal cannot have opened one."""
    job = edits.SCRATCH / f"bare-{Path(binary).name}"
    job.mkdir(mode=0o700)
    env = {"PATH": "/usr/bin:/bin", "HOME": str(job), "TMPDIR": str(edits.SCRATCH)}
    cases = [
        (("export",), "missing workflow id"),
        (("export", "a", "--file", "f", "--dir", "d"), "--file and --dir cannot be combined"),
        (("import",), "workflow import requires at least one path"),
        (("export", "a", "--overwrite"), "unsupported option --overwrite"),
        (("import", "a", "--compact"), "unsupported option --compact"),
        (("import", "a", "--scope", "user"), "unsupported option --scope"),
        (("export", "a", "--output", "table"), "invalid output format"),
        (("import", "a", "--output", "table"), "invalid output format"),
    ]
    for flag in REMOVED:
        message = f"{flag} has been removed; configure paths in ~/.config/noko/config.toml and use DB-backed " \
                  "workflow commands"
        for suffix in ("", "=x"):
            cases.append((("export", "a", flag + suffix), message))
            cases.append((("import", "a", flag + suffix), message))
    for args, message in cases:
        p = subprocess.run([binary, "workflow", *args], cwd=job, env=env, stdin=subprocess.DEVNULL,
                           capture_output=True, timeout=60)
        require(p.returncode == 2 and p.stdout == b"" and p.stderr == message.encode() + b"\n",
                f"usage {args}: {p.returncode} {p.stderr[:600]!r}")
    require(not list(job.iterdir()), "a usage refusal created files")


def existing_operations(binary):
    """A routing probe only. verify:legacy-workflowcli and verify:specialist-lifecycle own the evidence."""
    run("session-journeys", ["python", "-B", "tests/session_commands/journeys.py", binary])
    run("specialist-execute-help", [binary, "specialist", "execute", "--help"])
    run("specialist-serve-help", [binary, "specialist", "serve", "--help"])
    out = run("specialist-serve-once", [binary, "specialist", "serve", "--mock-scenario", "x.json"], expect=(1, 2))
    require("mock transport requires --once" in out, f"specialist serve: {out[:300]!r}")


def processes(speed):
    probe = RUN / "noko-probe"
    debug = RUN / "noko-debug"
    for binary, extra in ((debug, []), (probe, ["-define:NOKO_CATALOG_DURABILITY_PROBE=true"])):
        run(f"build-{binary.name}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--",
                                     "odin", "build", "odin/cmd/noko", "-o:none", "-vet",
                                     "-vet-packages:main,workflowcli", *extra, f"-out:{binary}"])
    for mode, binary in check_modes.select((("debug", str(debug)), ("speed", speed))):
        with ExitStack() as stack:
            for case in (export_case, round_trip, sources, overwrite, refusals, path_safety, export_failure):
                case(binary, stack)
                print(f"{mode} {case.__name__}: ok", flush=True)
            interrupted(binary, str(probe), stack)
            print(f"{mode} interrupted: ok", flush=True)
        usage(binary)
        print(f"{mode} usage: ok", flush=True)
    existing_operations(speed)


def main():
    require(len(sys.argv) == 2, "usage: check.py <noko binary>")
    speed = str(Path(sys.argv[1]).resolve(strict=True))
    os.chdir(ROOT)
    boundaries()
    edits.lean("odin/workflowcli/proofs/WorkflowTransfer.lean", "WorkflowTransfer", 5)
    unit()
    mutants(model())
    processes(speed)
    print(f"operator gaps gate ok, logs in {RUN}")


if __name__ == "__main__":
    main()
