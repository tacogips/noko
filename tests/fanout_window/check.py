#!/usr/bin/env python3
"""Real process acceptance for the standalone sliding fanout window.

usage: check.py ABS_DEBUG_NOKO ABS_SPEED_NOKO

Runs the actual debug and -o:speed noko executables through `workflow run` and
`workflow validate`. Agent workers are the offline fake_claude.py installed
through a real standalone launch grant (--authorize-launch --claude --workdir
--home), so every child is a real process in a real private directory. Overlap,
refill, the job cap, drain and reap are proven from the fixture's own
start/finish ledger and exclusive marker files, never from sleeps. No network,
no credential, no user data. Scratch lives under the Raven run directory.

Validate output is compared byte for byte with a value this script derives
itself from the plan source and its declared parameters. The revision is the
SHA-256 of the source bytes. The instance is the SHA-256 of "noko-instance-1",
the raw revision, a big-endian u32 parameter count and then each declared name
and default as a big-endian u32 byte count plus UTF-8 bytes. A plan without an
authored maxIssues reports 256. Nothing is captured from the binary.
"""
import hashlib
import json
import os
import re
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ARGS = sys.argv[1:]
if len(ARGS) != 2 or not any(ARGS) or not all(os.path.isabs(a) for a in ARGS if a):
    sys.exit("usage: check.py ABS_DEBUG_NOKO ABS_SPEED_NOKO")
BINS = check_modes.given({"debug": ARGS[0], "speed": ARGS[1]})
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "odin/runhost"))
from scratch import active_run  # noqa: E402

WORK = Path(os.path.realpath(tempfile.mkdtemp(prefix="fanout-window-", dir=active_run() or (ROOT / ".raven").resolve(strict=True))))
FAKE = (HERE / "fake_claude.py").read_text()
ENV = {"PATH": "/usr/bin:/bin"}
MODEL = "claude-sonnet-5-6"
MAX_ITEMS = 254
MAX_TEXT = 4096
JOIN_CEILING = 196633
MAX_SOURCE = 1 << 20
DEFAULT_MAX_ISSUES = 256

failures = []
checked = 0
live = []


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)


def fixture_text(body):
    """Executable text that runs body under the logical interpreter path."""
    exe = sys.executable
    plain = len(exe) < 100 and not any(ch.isspace() for ch in exe)
    if plain:
        return f"#!{exe}\n{body}"
    if any(ch in exe for ch in '"\\$`\n'):
        raise SystemExit("interpreter path cannot be quoted safely for the fixture header")
    return f'#!/bin/sh\n"exec" "{exe}" "$0" "$@"\n{body}'


# --- independent encoder of the join array ---------------------------------

def enc(text):
    out = ['"']
    for ch in text:
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ord(ch) < 0x20:
            out.append("\\u%04x" % ord(ch))
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def array(texts):
    return "[" + ",".join(enc(t) for t in texts) + "]\n"


# --- plan builders -----------------------------------------------------------

def plan(items, conc=2, window=True, worker="pass", params=None, fmt="noko-plan-1", extra_decl=None, edges=None):
    decl = {"items": items, "concurrency": conc}
    if window is not None:
        decl["window"] = window
    decl.update(extra_decl or {})
    doc = {
        "format": fmt, "id": "demo", "entryStepId": "start",
        "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "w", "kind": worker}, {"id": "j", "kind": "pass"}],
        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "w"}, {"id": "end", "nodeId": "j"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end", "fanoutDecl": decl}}],
    }
    if params:
        doc["parameters"] = params
    if edges:
        doc["steps"] += [{"id": "each2", "nodeId": "w"}, {"id": "end2", "nodeId": "j"}]
        doc["transitions"].append({"fromStepId": "end", "target": {"kind": "fanout", "targetStepId": "each2", "joinStepId": "end2",
                                                                  "fanoutDecl": {"items": edges, "concurrency": 2, "window": True}}})
    return json.dumps(doc, ensure_ascii=False, separators=(",", ":"))


def tokens(n):
    return [f"item{k} @@{k}@@" for k in range(n)]


TEMPLATES = ["日本語", 'say "hi"', "tab\there", "back\\slash", "new\nline", "emoji \U0001F600", "ctl\x01\x1f", "same", "same", "plain"]


def mixed(n, tagged):
    """n operands mixing literals and parameters, as (operand json, resolved text)."""
    out = []
    for k in range(n):
        tag = f" @@{k}@@" if tagged else ""
        if k in (4, 11):
            name = "p" if k == 4 else "q"
            out.append(({"param": name}, f"{name}-default{tag}"))
        else:
            text = TEMPLATES[k % len(TEMPLATES)] + tag
            out.append((text, text))
    return out


MIXED_PARAMS = [{"name": "p", "type": "text", "default": "p-default"}, {"name": "q", "type": "text", "default": "q-default"}]


def mixed_params(tagged):
    return [{"name": "p", "type": "text", "default": "p-default" + (" @@4@@" if tagged else "")},
            {"name": "q", "type": "text", "default": "q-default" + (" @@11@@" if tagged else "")}]


# --- case workspace ------------------------------------------------------------

class Case:
    n = 0

    def __init__(self, label):
        Case.n += 1
        self.dir = WORK / f"case{Case.n}-{label}"
        self.dir.mkdir()
        self.rec = self.dir / "record"
        self.wd = self.dir / "wd"
        self.home = self.dir / "home"
        for d in (self.rec, self.wd, self.home):
            d.mkdir(mode=0o700)
            os.chmod(d, 0o700)
        bindir = self.dir / "bin"
        bindir.mkdir()
        self.exe = bindir / "claude"
        self.exe.write_text(fixture_text(FAKE.replace("__RECORD__", str(self.rec))))
        self.exe.chmod(0o755)
        self.file = self.dir / "plan.json"

    def grant(self):
        return ["--authorize-launch", "--claude", str(self.exe), "--workdir", str(self.wd), "--home", str(self.home), "--model", MODEL]

    def control(self, hold=None, fail=None):
        (self.rec / "control.json").write_text(json.dumps({"hold": {str(k): v for k, v in (hold or {}).items()}, "fail": fail or []}))

    def release(self, k):
        (self.rec / f"release-{k}").write_text("")

    def events(self):
        path = self.rec / "ledger.log"
        if not path.exists():
            return []
        return [line.split() for line in path.read_text().splitlines() if line.strip()]

    def state(self):
        """Every path and the bytes of every file under the case directory."""
        out = {}
        for p in sorted(self.dir.rglob("*")):
            rel = str(p.relative_to(self.dir))
            out[rel] = hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else "dir"
        return out


def spawn(bin_path, argv):
    p = subprocess.Popen([bin_path, *argv], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, start_new_session=True)
    live.append(p)
    return p


def run(bin_path, argv, timeout=180, *, cwd=None, env=ENV):
    r = subprocess.run([bin_path, *argv], capture_output=True, timeout=timeout, cwd=cwd, env=env)
    return r.returncode, r.stdout, r.stderr


def wait_events(case, proc, ready, timeout=60):
    """Poll the ledger until ready(events) holds or the process ends. Waiting only."""
    end = time.time() + timeout
    while time.time() < end:
        if ready(case.events()):
            return True
        if proc.poll() is not None:
            return ready(case.events())
        time.sleep(0.01)
    return False


def dead(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False
    return False


def verdict(events):
    """Starts, finishes, duplicate markers and the peak number of live children."""
    started, finished, dups = [], [], []
    now, peak = set(), 0
    for e in events:
        if e[0] == "start":
            started.append(int(e[1]))
            now.add(int(e[1]))
            peak = max(peak, len(now))
        elif e[0] == "finish":
            finished.append(int(e[1]))
            now.discard(int(e[1]))
        elif e[0] == "dup":
            dups.append(int(e[1]))
    return started, finished, dups, peak


def pids(events):
    return [int(e[2]) for e in events if e[0] in ("start", "finish")]


def expect(mode, what, got, want):
    check(got == want, f"[{mode}] {what}: got {got!r} want {want!r}")


# --- validate ------------------------------------------------------------------

def be32(n):
    return struct.pack(">I", n)


def expected_validate(source):
    """Exact validate stdout derived from the source text alone."""
    raw = source.encode("utf-8")
    revision = hashlib.sha256(raw).digest()
    rows = json.loads(source).get("parameters", [])
    h = hashlib.sha256()
    h.update(b"noko-instance-1")
    h.update(revision)
    h.update(be32(len(rows)))
    for row in rows:
        for part in (row["name"], row["default"]):
            data = part.encode("utf-8")
            h.update(be32(len(data)))
            h.update(data)
    return (b'{"revision":"' + revision.hex().encode() + b'","instance":"' + h.hexdigest().encode()
            + b'","maxIssues":' + str(DEFAULT_MAX_ISSUES).encode() + b"}\n")


def validate_shape(name, source):
    want = expected_validate(source)
    for mode, b in BINS.items():
        c = Case(f"validate-{name}-{mode}")
        c.file.write_bytes(source.encode("utf-8"))
        before = c.state()
        code, out, err = run(b, ["workflow", "validate", "--file", str(c.file)])
        check((code, out, err) == (0, want, b""), f"[{mode}] validate {name}: {code} {err!r} got {out[:200]!r} want {want!r}")
        check(c.state() == before and c.events() == [], f"[{mode}] validate {name} writes nothing and launches nothing")


def case_validate_counts():
    # The reported limit is the default for an unbounded plan, not the item count.
    # Execution credits are covered by the separate step budget cases.
    for n in (0, 1, 2, 17, MAX_ITEMS):
        validate_shape(f"n{n}", plan([f"i{k}" for k in range(n)]))
    # Identity covers order, text, capacity, the option and bindings.
    base = plan(["a", "b", "c"])
    ids = {
        "base": base, "order": plan(["b", "a", "c"]), "text": plan(["a", "b", "d"]), "cap1": plan(["a", "b", "c"], conc=1),
        "legacy": plan(["a", "b", "c"], window=None),
        "param-default": plan([{"param": "p"}, "b"], params=[{"name": "p", "type": "text", "default": "a"}]),
        "param-other": plan([{"param": "p"}, "b"], params=[{"name": "p", "type": "text", "default": "z"}]),
    }
    got = {}
    for name, src in ids.items():
        validate_shape(f"identity-{name}", src)
        got[name] = expected_validate(src)
    check(len(set(got.values())) == len(got), f"every identity input changes the revision: {got}")


REJECTS = {}


def reject_sources():
    two = ["a", "b"]
    good = plan(two)
    r = {
        "window-false": plan(two, window=False),
        "window-null": good.replace('"window":true', '"window":null'),
        "window-string": good.replace('"window":true', '"window":"true"'),
        "window-number": good.replace('"window":true', '"window":1'),
        "window-duplicate": good.replace('"window":true', '"window":true,"window":true'),
        "unknown-key": plan(two, extra_decl={"slide": 1}),
        "conc-zero": plan(two, conc=0),
        "conc-three": plan(two, conc=3),
        "conc-fraction": good.replace('"concurrency":2', '"concurrency":1.5'),
        "conc-overflow": good.replace('"concurrency":2', '"concurrency":99999999999999999999999'),
        "conc-missing": good.replace('"concurrency":2,', ""),
        "items-255": plan([f"i{k}" for k in range(MAX_ITEMS + 1)]),
        "cumulative-255": plan([f"a{k}" for k in range(127)], edges=[f"b{k}" for k in range(128)]),
        "item-oversize": plan(["x" * (MAX_TEXT + 1)]),
        "bad-reference": plan([{"param": "missing"}]),
        "local-v1": plan(two, fmt="noko-local-v1"),
        "oversize-source": plan(two) + " " * MAX_SOURCE,
    }
    return r


def snapshot(root):
    """Capture the fixture tree without following symlinks."""
    entries = {}

    def visit(directory):
        for path in directory.iterdir():
            kind = stat.S_IFMT(path.lstat().st_mode)
            content = None
            if kind == stat.S_IFLNK:
                content = os.readlink(path)
            elif kind == stat.S_IFREG:
                content = path.read_bytes()
            elif kind == stat.S_IFDIR:
                visit(path)
            entries[path.relative_to(root)] = (kind, content)

    visit(root)
    return entries


def validate_positional_rejects():
    cases = {
        "does-not-exist": (1, b"", b"noko: workflow description: catalog unavailable\n"),
        "a..b": (2, b"", b"noko: workflow: usage\n"),
    }
    for mode, b in BINS.items():
        for operand, want in cases.items():
            with tempfile.TemporaryDirectory(prefix="validate-positional-", dir=WORK) as directory:
                root = Path(directory)
                home, cwd, tmp = (root / name for name in ("home", "wd", "tmp"))
                for path in (home, cwd, tmp):
                    path.mkdir(mode=0o700)
                env = {**ENV, "HOME": str(home), "TMPDIR": str(tmp), "TMP": str(tmp), "TEMP": str(tmp)}
                before = snapshot(root)
                got = run(b, ["workflow", "validate", operand], cwd=cwd, env=env)
                after = snapshot(root)
                expect(mode, f"validate {operand}", got, want)
                check(after == before, f"[{mode}] validate {operand} writes nothing")


def case_validate_rejects():
    for name, src in reject_sources().items():
        outs = {}
        for mode, b in BINS.items():
            c = Case(f"vreject-{name}-{mode}")
            c.file.write_text(src)
            before = c.state()
            code, out, err = run(b, ["workflow", "validate", "--file", str(c.file)])
            check(code == 1 and out == b"" and err.startswith(b"noko: workflow: ") and err.endswith(b"\n") and err.count(b"\n") == 1,
                  f"[{mode}] validate rejects {name}: {code} {out[:40]!r} {err!r}")
            check(c.state() == before and c.events() == [], f"[{mode}] validate {name} reject writes nothing")
            outs[mode] = err
        if len(outs) > 1:
            check(outs.get("debug") == outs.get("speed"), f"validate reject {name}: same diagnostic in {check_modes.describe(outs)}")
    validate_shape("item-4096", plan(["x" * MAX_TEXT]))
    validate_positional_rejects()


# --- pass-worker runs -----------------------------------------------------------

def run_plan(mode, label, source, opts=(), strict=False):
    c = Case(f"{label}-{mode}")
    c.file.write_text(source)
    argv = ["workflow", "run", "--file", str(c.file), *opts] if strict else ["workflow", "run", *opts, str(c.file)]
    return c, run(BINS[mode], argv)


def case_pass_runs():
    mixed17 = mixed(17, False)
    cases = {
        "two": (plan(["left", "right"]), ["left", "right"]),
        "empty": (plan([]), []),
        "single-cap1": (plan(["only"], conc=1), ["only"]),
        "single-cap2": (plan(["only"], conc=2), ["only"]),
        "equal": (plan(["same", "same", "same"]), ["same", "same", "same"]),
        "cap1-17": (plan([f"i{k}" for k in range(17)], conc=1), [f"i{k}" for k in range(17)]),
        "mixed17": (plan([o for o, _ in mixed17], params=mixed_params(False)), [t for _, t in mixed17]),
        "n254": (plan([f"i{k}" for k in range(MAX_ITEMS)]), [f"i{k}" for k in range(MAX_ITEMS)]),
        "item-4096": (plan(["é" * 2048]), ["é" * 2048]),
    }
    budgets = {"empty": 2, "two": 4, "mixed17": 19, "n254": 256}
    for mode in BINS:
        for name, (src, texts) in cases.items():
            c, (code, out, err) = run_plan(mode, name, src)
            expect(mode, f"{name} bytes", (code, out, err), (0, array(texts).encode(), b""))
            if name in budgets:
                need = budgets[name]
                c, (code, out, err) = run_plan(mode, f"{name}-exact", src, ["--max-steps", str(need)])
                expect(mode, f"{name} exact budget {need}", (code, out, err), (0, array(texts).encode(), b""))
                c, (code, out, err) = run_plan(mode, f"{name}-short", src, ["--max-steps", str(need - 1)])
                expect(mode, f"{name} one short {need - 1}", (code, out, err), (1, b"", b"noko: workflow run: step_limit\n"))
        # The strict file form returns the same bytes and strict locations.
        c, (code, out, err) = run_plan(mode, "strict", cases["two"][0], strict=True)
        expect(mode, "strict run", (code, out, err), (0, b'["left","right"]\n', b""))
        c, (code, out, err) = run_plan(mode, "strict-bad", plan(["a"], window=False), strict=True)
        check(code == 1 and out == b"" and err.startswith(b"noko: workflow: "), f"[{mode}] strict run rejects with a location: {err!r}")


def case_join_ceiling():
    # Exactly 196633 bytes of array is accepted and one more byte is a limit.
    total = JOIN_CEILING - 2 - 3 * 49 + 1  # chars across 49 items for the ceiling
    n = 49
    for extra, want_ok in ((0, True), (1, False)):
        t = total + extra
        lengths = [t // n + (1 if i < t % n else 0) for i in range(n)]
        check(max(lengths) <= MAX_TEXT, "ceiling items fit the item limit")
        items = ["a" * length for length in lengths]
        text = array(items)
        check(len(text.encode()) - 1 == JOIN_CEILING + extra, f"ceiling construction is {JOIN_CEILING + extra} bytes")
        for mode in BINS:
            c, (code, out, err) = run_plan(mode, f"ceiling-{extra}", plan(items))
            if want_ok:
                expect(mode, "join at the ceiling", (code, out, err), (0, text.encode(), b""))
            else:
                expect(mode, "join one byte over", (code, out, err), (1, b"", b"noko: workflow run: limit\n"))


def case_run_rejects():
    for name, src in reject_sources().items():
        outs = {}
        for mode in BINS:
            c = Case(f"rreject-{name}-{mode}")
            c.file.write_text(src)
            before = c.state()
            code, out, err = run(BINS[mode], ["workflow", "run", *c.grant(), str(c.file)])
            check(code == 1 and out == b"" and re.fullmatch(rb"noko: workflow run: [a-z_]+\n", err) is not None,
                  f"[{mode}] run rejects {name}: {code} {out[:40]!r} {err!r}")
            check(c.state() == before and c.events() == [], f"[{mode}] run {name} reject writes nothing and starts nothing")
            outs[mode] = err
        if len(outs) > 1:
            check(outs.get("debug") == outs.get("speed"), f"run reject {name}: same line in {check_modes.describe(outs)}")
    for mode in BINS:
        c = Case(f"plain-{mode}")
        for label, text, line in (("syntax", "{", b"noko: workflow run: invalid_json\n"),
                                  ("missing-entry", json.dumps(dict(json.loads(plan(["a"])), entryStepId="nope")), b"noko: workflow run: invalid_plan\n")):
            c.file.write_text(text)
            expect(mode, f"run {label}", run(BINS[mode], ["workflow", "run", str(c.file)]), (1, b"", line))


def case_closed_paths():
    for mode in BINS:
        # Control: the legacy plan runs through the durable path, the tagged one is refused.
        legacy = json.dumps({
            "format": "noko-local-v1", "id": "demo", "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "w", "kind": "pass"},
                      {"id": "j", "kind": "pass"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "w"}, {"id": "end", "nodeId": "j"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                                                               "fanoutDecl": {"items": ["a", "b"], "concurrency": 2}}}]})
        windowed = plan(["a", "b"])
        c = Case(f"closed-control-{mode}")
        store = c.dir / "store"
        store.mkdir(mode=0o700)
        c.file.write_text(legacy)
        code, out, err = run(BINS[mode], ["workflow", "run", "--store", str(store), "--run-id", "1", str(c.file)])
        check(code == 0, f"[{mode}] control: legacy plan runs on the durable path: {code} {err!r}")
        c2 = Case(f"closed-window-{mode}")
        store2 = c2.dir / "store"
        store2.mkdir(mode=0o700)
        c2.file.write_text(windowed)
        before = c2.state()
        code, out, err = run(BINS[mode], ["workflow", "run", "--store", str(store2), "--run-id", "1", str(c2.file)])
        check(code != 0 and out == b"" and c2.events() == [], f"[{mode}] durable path refuses the window plan: {code} {out[:40]!r} {err!r}")
        check(c2.state() == before, f"[{mode}] durable refusal leaves no store state")
        # An agent window plan without a grant is denied before any launch.
        c3 = Case(f"denied-{mode}")
        c3.file.write_text(plan(tokens(3), worker="agent"))
        before = c3.state()
        expect(mode, "no grant", run(BINS[mode], ["workflow", "run", str(c3.file)]), (1, b"", b"noko: workflow run: denied\n"))
        check(c3.events() == [] and c3.state() == before, f"[{mode}] denied run starts nothing")
        rel = ["workflow", "run", "--authorize-launch", "--claude", "claude", "--workdir", str(c3.wd), "--home", str(c3.home), str(c3.file)]
        expect(mode, "relative executable", run(BINS[mode], rel), (2, b"", b"noko: workflow run: usage\n"))
        check(c3.events() == [], f"[{mode}] usage run starts nothing")
        # Shortage at entry starts nothing: a source needs source, workers and join.
        expect(mode, "agent shortage", run(BINS[mode], ["workflow", "run", *c3.grant(), "--max-steps", "4", str(c3.file)]),
               (1, b"", b"noko: workflow run: step_limit\n"))
        check(c3.events() == [], f"[{mode}] shortage at entry launches nothing")


# --- real agent workers: overlap, refill, cap and join ------------------------------

def agent_run(mode, label, items, conc, hold=None, extra=(), params=None):
    c = Case(f"{label}-{mode}")
    c.control(hold=hold)
    c.file.write_text(plan(items, conc=conc, worker="agent", params=params))
    r = run(BINS[mode], ["workflow", "run", *c.grant(), *extra, str(c.file)])
    return c, r


def judge(mode, label, c, r, n, conc, want_peak=None):
    code, out, err = r
    expect(mode, f"{label} bytes", (code, out, err), (0, array([f"r{k}" for k in range(n)]).encode(), b""))
    started, finished, dups, peak = verdict(c.events())
    check(sorted(started) == list(range(n)) and sorted(finished) == list(range(n)) and dups == [],
          f"[{mode}] {label} one start and one finish per index: {started} {finished} {dups}")
    check(peak <= conc, f"[{mode}] {label} never exceeds the job cap {conc}: peak {peak}")
    if want_peak is not None:
        check(peak == want_peak, f"[{mode}] {label} peak {peak} want {want_peak}")
    check(all(dead(p) for p in pids(c.events())), f"[{mode}] {label} leaves no surviving child")
    # Child start order is a scheduler race, so it is only exact when serial.
    if conc == 1:
        check(started == sorted(started), f"[{mode}] {label} issues indices in order: {started}")
    return started, finished


def case_barrier_refill():
    n = 6
    for mode in BINS:
        # Item 0 is held until item 2 starts, which needs 1 to return first.
        c, r = agent_run(mode, "barrier", tokens(n), 2, hold={0: "start-2"})
        started, finished = judge(mode, "barrier", c, r, n, 2, want_peak=2)
        if finished:
            ev = [(e[0], int(e[1])) for e in c.events() if e[0] in ("start", "finish")]
            check(ev.index(("finish", 1)) < ev.index(("start", 2)) < ev.index(("finish", 0)),
                  f"[{mode}] item 2 starts after 1 returned and before 0 returned")
        # Repeated refills while 0 stays blocked: 2, 3 and 4 start before 0 returns.
        c, r = agent_run(mode, "repeated", tokens(8), 2, hold={0: "start-4"})
        started, finished = judge(mode, "repeated refill", c, r, 8, 2, want_peak=2)
        check(all(finished.index(k) < finished.index(0) for k in (1, 2, 3)),
              f"[{mode}] repeated refill: 1, 2 and 3 return while 0 stays blocked: {finished}")
        # A different completion order must give the same bytes.
        c, r = agent_run(mode, "reverse", tokens(n), 2, hold={1: "start-2"})
        judge(mode, "later sibling held", c, r, n, 2, want_peak=2)
        # Capacity one is strictly serial, a singleton and the cap-two default also run.
        c, r = agent_run(mode, "cap1", tokens(5), 1)
        judge(mode, "capacity one", c, r, 5, 1, want_peak=1)
        c, r = agent_run(mode, "single", tokens(1), 2)
        judge(mode, "singleton", c, r, 1, 2, want_peak=1)
        c, r = agent_run(mode, "empty", [], 1)
        check(r == (0, b"[]\n", b"") and c.events() == [], f"[{mode}] empty wave joins with zero launches: {r}")


def case_mixed_through_agents():
    ops = mixed(17, True)
    for mode in BINS:
        c, r = agent_run(mode, "mixed17", [o for o, _ in ops], 2, hold={0: "start-2"}, params=mixed_params(True))
        judge(mode, "17 mixed operands", c, r, 17, 2, want_peak=2)
        c, r = agent_run(mode, "budget", tokens(17), 2, extra=["--max-steps", "19"])
        judge(mode, "17 items at exactly 19 steps", c, r, 17, 2)
        c, r = agent_run(mode, "short", tokens(17), 2, extra=["--max-steps", "18"])
        check(r == (1, b"", b"noko: workflow run: step_limit\n") and c.events() == [], f"[{mode}] one step short launches nothing: {r}")


# --- failure, cancellation, drain and reap -----------------------------------------------

def settled(mode, label, c, p, forbid_start):
    out, err = p.communicate(timeout=120)
    started, finished, dups, peak = verdict(c.events())
    check(p.returncode != 0 and out == b"", f"[{mode}] {label}: terminal failure with no partial array: {p.returncode} {out[:40]!r} {err!r}")
    check(re.fullmatch(rb"noko: workflow run: [a-z_]+\n", err) is not None or p.returncode < 0 or p.returncode >= 128,
          f"[{mode}] {label}: one terminal line: {err!r}")
    check(all(k not in started for k in forbid_start), f"[{mode}] {label}: no start after stop: {started}")
    check(dups == [] and peak <= 2, f"[{mode}] {label}: single start per index and cap held")
    check(all(dead(x) for x in pids(c.events())), f"[{mode}] {label}: every started child reaped before exit")
    return started, finished


def case_failure_and_cancel():
    for mode in BINS:
        # Item 1 fails while item 0 stays blocked. 0 must be drained and 2 never starts.
        c = Case(f"fail-{mode}")
        c.control(hold={0: "release"}, fail=[1])
        c.file.write_text(plan(tokens(6), worker="agent"))
        p = spawn(BINS[mode], ["workflow", "run", *c.grant(), str(c.file)])
        started, finished = settled(mode, "failure with a blocked sibling", c, p, forbid_start=(2, 3, 4, 5))
        check(0 in started and 1 in started and 0 not in finished, f"[{mode}] blocked item never finishes: {started} {finished}")

        # Failure on a refilled item while 0 is still blocked.
        c = Case(f"fail-refill-{mode}")
        c.control(hold={0: "release"}, fail=[3])
        c.file.write_text(plan(tokens(6), worker="agent"))
        p = spawn(BINS[mode], ["workflow", "run", *c.grant(), str(c.file)])
        started, finished = settled(mode, "failure after refills", c, p, forbid_start=(4, 5))
        # Starts of 0 and 1 race after issue, so only the set and the causal chain are exact.
        check(sorted(started) == [0, 1, 2, 3], f"[{mode}] exactly children 0, 1, 2, 3 started: {started}")
        check(0 not in finished and finished == [1, 2], f"[{mode}] sibling 0 stays pinned, 1 then 2 returned: {finished}")
        ev = [(e[0], int(e[1])) for e in c.events() if e[0] in ("start", "finish")]
        want = [("finish", 1), ("start", 2), ("finish", 2), ("start", 3)]
        if all(x in ev for x in want):
            check(ev.index(want[0]) < ev.index(want[1]) < ev.index(want[2]) < ev.index(want[3]),
                  f"[{mode}] refill causality: 1 finishes, 2 starts, 2 finishes, 3 starts: {ev}")
        else:
            check(False, f"[{mode}] refill events missing: {ev}")

        # Cancel during a refill: 0 and 2 are blocked, 3 is waiting for a slot.
        c = Case(f"cancel-{mode}")
        c.control(hold={0: "release", 2: "release"})
        c.file.write_text(plan(tokens(6), worker="agent"))
        p = spawn(BINS[mode], ["workflow", "run", *c.grant(), str(c.file)])
        ok = wait_events(c, p, lambda ev: any(e[0] == "start" and e[1] == "2" for e in ev))
        check(ok, f"[{mode}] cancel case reaches the refill of item 2")
        p.send_signal(signal.SIGINT)
        started, finished = settled(mode, "cancellation during refill", c, p, forbid_start=(3, 4, 5))
        check(finished == [1], f"[{mode}] only the item that returned before the signal finished: {finished}")

        # Cancellation racing the final success never yields a partial array.
        c = Case(f"race-{mode}")
        c.control(hold={2: "release"})
        c.file.write_text(plan(tokens(3), worker="agent"))
        p = spawn(BINS[mode], ["workflow", "run", *c.grant(), str(c.file)])
        ok = wait_events(c, p, lambda ev: any(e[0] == "start" and e[1] == "2" for e in ev))
        check(ok, f"[{mode}] race case reaches the last item")
        p.send_signal(signal.SIGINT)
        c.release(2)
        out, err = p.communicate(timeout=120)
        started, finished, dups, peak = verdict(c.events())
        won = (p.returncode, out) == (0, array(["r0", "r1", "r2"]).encode())
        lost = p.returncode != 0 and out == b""
        check(won or lost, f"[{mode}] race ends in the full array or nothing: {p.returncode} {out!r} {err!r}")
        check(sorted(started) == [0, 1, 2] and dups == [] and all(dead(x) for x in pids(c.events())),
              f"[{mode}] race starts each index once and reaps every child: {started}")


def reap_live():
    for p in live:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        try:
            p.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            check(False, "a noko process outlived its case")
    live.clear()


def main():
    for name, fn in list(globals().items()):
        if name.startswith("case_") and callable(fn):
            try:
                fn()
            except Exception as exc:
                check(False, f"{name} raised {exc!r}")
            reap_live()
    print(f"checked={checked} failures={len(failures)}")
    sys.exit(1 if failures else 0)


main()
