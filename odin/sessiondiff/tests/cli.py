#!/usr/bin/env python3
"""Real CLI fixtures for `noko session diff LEFT RIGHT --store ROOT [--output json]`.

Usage: cli.py DEBUG_NOKO SPEED_NOKO BARRIER_NOKO (absolute paths).

Every run uses synthetic literal workflows or the offline scripted Claude
fixture inside a private directory under the Raven run directory. Nothing
touches a user folder, a provider or the network. The checks cover identical,
self, changed, policy-only, incompatible, stale, mutated, busy-writer,
nonterminal, output-error and race outcomes. A failed diff must write nothing
to stdout and every case compares the whole store before and after.
"""
import hashlib
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

if len(sys.argv) != 4 or not all(os.path.isabs(a) for a in sys.argv[1:] if a) or not (sys.argv[1] and sys.argv[3]):
    sys.exit("usage: cli.py ABS_DEBUG_NOKO ABS_SPEED_NOKO ABS_BARRIER_NOKO")
DEBUG, SPEED, BARRIER = sys.argv[1:]
ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "odin/runhost"))
from scratch import active_run  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

WORK = Path(tempfile.mkdtemp(prefix="sessiondiff-cli-", dir=active_run() or (ROOT / ".raven").resolve(strict=True)))
ENV = {"PATH": "/usr/bin:/bin"}
FIXED_ERR = "noko session: error: confirmed comparison unavailable\n"
SENTINEL = "SYNTHETIC-DIFF-SECRET"
failures = []
checked = 0
procs = []


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)
    return bool(cond)


def lit(i, text):
    return {"id": i, "kind": "literal", "text": text}


def node(i, kind):
    return {"id": i, "kind": kind}


def step(i, n):
    return {"id": i, "nodeId": n}


def local(src, dst, **extra):
    return {"fromStepId": src, "target": {"kind": "local", "toStepId": dst, **extra}}


def fanout(src, worker, join, items, conc):
    return {"fromStepId": src, "target": {"kind": "fanout", "targetStepId": worker, "joinStepId": join,
                                           "fanoutDecl": {"items": items, "concurrency": conc}}}


def wf(nodes, steps, transitions, entry="start"):
    return {"format": "noko-local-v1", "id": "t", "entryStepId": entry,
            "nodes": nodes, "steps": steps, "transitions": transitions}


FANOUT2 = wf([lit("seed", "go"), node("copy", "pass")],
             [step("start", "seed"), step("each", "copy"), step("end", "copy")],
             [fanout("start", "each", "end", ["left", "right"], 2)])
FANOUT3 = wf([lit("seed", "go"), node("copy", "pass")],
             [step("start", "seed"), step("each", "copy"), step("end", "copy")],
             [fanout("start", "each", "end", ["left", "right", "third"], 2)])
LINEAR = wf([lit("seed", "go"), node("copy", "pass")],
            [step("start", "seed"), step("end", "copy")], [local("start", "end")])
OTHER = wf([lit("seed", f"other {SENTINEL}"), node("copy", "pass")],
           [step("start", "seed"), step("end", "copy")], [local("start", "end")])
CHAIN = wf([lit("askn", "ask"), node("ag", "agent"), node("cp", "pass")],
           [step("start", "askn"), step("a", "ag"), step("end", "cp")],
           [local("start", "a"), local("a", "end")])


class Case:
    _next = 0

    def __init__(self):
        Case._next += 1
        self.dir = WORK / f"case{Case._next}"
        self.dir.mkdir(parents=True)
        self.store = self.dir / "store"
        self.store.mkdir(mode=0o700)
        self.home = self.dir / "home"
        self.home.mkdir()
        self.wd = self.dir / "wd"
        self.wd.mkdir()
        claude = self.dir / "claude"
        claude.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        claude.chmod(0o755)
        self.claude = claude

    def script(self, rules):
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))

    def grant(self, *extra):
        return ["--authorize-launch", "--claude", str(self.claude), "--workdir", str(self.wd),
                "--home", str(self.home), *extra]

    def write_wf(self, obj, name="wf.json"):
        p = self.dir / name
        p.write_text(json.dumps(obj))
        return p

    def run_id(self, binary, rid, obj, *extra):
        p = self.write_wf(obj, f"wf-{rid}.json")
        r = subprocess.run([binary, "workflow", "run", "--store", str(self.store), "--run-id", str(rid), *extra, str(p)],
                           capture_output=True, text=True, env=ENV, timeout=60)
        return r

    def diff(self, binary, left, right, *extra, store=None):
        return subprocess.run([binary, "session", "diff", str(left), str(right), "--store", str(store or self.store), *extra],
                              capture_output=True, text=True, env=ENV, timeout=60)

    def agent_run(self, rid, reply, *extra):
        self.script([{"prompt": "ask", "action": "reply", "text": reply}])
        return self.run_id(DEBUG, rid, CHAIN, *self.grant(*extra))


def snapshot(store):
    snap = {}
    for p in sorted(Path(store).rglob("*")):
        st = p.lstat()
        key = str(p.relative_to(store))
        data = b"" if p.is_dir() or p.is_symlink() else p.read_bytes()
        snap[key] = (st.st_ino, st.st_mode, st.st_size, st.st_mtime_ns, hashlib.sha256(data).hexdigest())
    return snap


def journal(store, rid):
    for p in sorted(Path(store).iterdir()):
        j = p / "journal"
        if p.is_dir() and j.is_file() and p.name.lstrip("0") == str(rid):
            return j
    return None


def count(v):
    """Strict counter parse. Counts are unquoted JSON u32 integers. No bool, string or default."""
    if isinstance(v, int) and not isinstance(v, bool) and 0 <= v <= 0xFFFFFFFF:
        return v
    return None


def counts(body):
    """The added, removed, changed and unchanged counters, or None when any is malformed."""
    out = tuple(count(body.get(k)) for k in ("added", "removed", "changed", "unchanged"))
    return None if any(v is None for v in out) else out


def parse(text):
    try:
        return json.loads(text)
    except ValueError:
        return None


def refused(r, why):
    check(r.returncode == 1 and r.stdout == "" and r.stderr == FIXED_ERR,
          f"{why}: exit {r.returncode} out {r.stdout!r} err {r.stderr!r}")


def both(fn):
    for name, binary in check_modes.given((("debug", DEBUG), ("speed", SPEED))):
        fn(name, binary)


def wait_for(path, timeout=25):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if path.exists():
            return True
        time.sleep(0.02)
    return False


def kill_group(p):
    """Kill a child started with start_new_session and everything it spawned, then reap it."""
    if p.poll() is None:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
    try:
        p.wait(timeout=10)
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait(timeout=10)


POINTS = ("after-left", "after-collect", "before-fence")


def barrier_start(gate, hold, *args):
    """Start the barrier build holding only `hold`. Every other point is released before launch."""
    gate.mkdir(exist_ok=True)
    for point in POINTS:
        if point != hold:
            (gate / f"release-{point}").touch()
    p = subprocess.Popen([BARRIER, "session", "diff", *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                         text=True, env={**ENV, "NOKO_DIFF_BARRIER": str(gate)}, start_new_session=True)
    procs.append(p)
    return p


def main_cases():
    # ---- identical runs, self comparison, deterministic output ----------
    c = Case()
    for rid in (1, 2):
        check(c.run_id(DEBUG, rid, FANOUT2).returncode == 0, f"fixture run {rid}")
    before = snapshot(c.store)

    def identical(name, binary):
        r = c.diff(binary, 1, 2, "--output", "json")
        d = parse(r.stdout) if r.returncode == 0 else None
        body = (d or {}).get("diff", {})
        check(r.returncode == 0 and r.stderr == "" and body.get("equal") is True and body.get("compatible") is True,
              f"{name}: identical distinct runs are equal: {r.returncode} {r.stderr!r}")
        got = counts(body)
        check(got is not None, f"{name}: every counter is a plain integer")
        check(got is not None and got[:3] == (0, 0, 0) and body.get("entries") == [], f"{name}: identical runs have no deltas")
        check(got is not None and got[3] > 0, f"{name}: exact unchanged count is reported")
        again = c.diff(binary, 1, 2, "--output", "json")
        check(again.stdout == r.stdout, f"{name}: output is deterministic")
        text = c.diff(binary, 1, 2)
        check(text.returncode == 0 and text.stdout.strip() != "" and "{" not in text.stdout, f"{name}: text output")
        selfr = c.diff(binary, 1, 1, "--output", "json")
        sb = (parse(selfr.stdout) or {}).get("diff", {})
        check(selfr.returncode == 0 and sb.get("equal") is True, f"{name}: self comparison is equal")
        for forbidden in (str(WORK), str(c.store), SENTINEL):
            check(forbidden not in r.stdout, f"{name}: no leak of a path or source text")

    both(identical)
    check(snapshot(c.store) == before, "diff wrote nothing to the store")

    # ---- added and removed rows with stable bidirectional ordering ------
    c = Case()
    check(c.run_id(DEBUG, 1, FANOUT2).returncode == 0 and c.run_id(DEBUG, 2, FANOUT3).returncode == 0, "fanout runs")
    before = snapshot(c.store)

    # FANOUT2 and FANOUT3 are different definitions: incompatible by design, counts are null.
    def fanout_incompatible(name, binary):
        d = (parse(c.diff(binary, 1, 2, "--output", "json").stdout) or {}).get("diff", {})
        check(d.get("compatible") is False and d.get("equal") is False,
              f"{name}: different fanout definitions are incompatible")
        check(all(d.get(k) is None for k in ("added", "removed", "changed", "unchanged")),
              f"{name}: incompatible fanout counts are null")

    both(fanout_incompatible)
    check(snapshot(c.store) == before, "incompatible fanout compare wrote nothing")

    # Compatible pair: the same FANOUT2 bytes; run 1 stops on an exhausted step budget.
    c = Case()
    check(c.run_id(DEBUG, 1, FANOUT2, "--max-steps", "3").returncode == 1, "budget-exhausted run exits 1")
    check(c.run_id(DEBUG, 2, FANOUT2).returncode == 0, "complete run exits 0")
    before = snapshot(c.store)

    def compatible_rows(name, binary):
        a = (parse(c.diff(binary, 1, 2, "--output", "json").stdout) or {}).get("diff", {})
        b = (parse(c.diff(binary, 2, 1, "--output", "json").stdout) or {}).get("diff", {})
        check(a.get("compatible") is True and b.get("compatible") is True, f"{name}: same definition is compatible")
        check(a.get("equal") is False and b.get("equal") is False, f"{name}: budget-cut run differs")
        for body in (a, b):
            for k in ("added", "removed", "changed", "unchanged"):
                v = body.get(k)
                check(type(v) is int, f"{name}: {k} is a plain JSON integer, got {v!r}")
        check(counts(a) == (1, 0, 0, 3), f"{name}: forward counts exact: {counts(a)}")
        check(counts(b) == (0, 1, 0, 3), f"{name}: reverse counts exact: {counts(b)}")
        ea, eb = a.get("entries", []), b.get("entries", [])
        check(len(ea) == 1 and len(eb) == 1, f"{name}: exactly one one-sided entry each way")
        if len(ea) == 1 and len(eb) == 1:
            x, y = ea[0], eb[0]
            check(x.get("kind") == "added" and y.get("kind") == "removed", f"{name}: entry kinds added/removed")
            pos = ("step", "wave", "item", "occurrence")
            check(all(type(x.get(k)) is int for k in pos) and [x.get(k) for k in pos] == [y.get(k) for k in pos],
                  f"{name}: one-sided entry index is identical in both directions: {x!r} {y!r}")
            check(x.get("left") == "absent" and x.get("right") != "absent", f"{name}: added row is right-sided")
            check(y.get("right") == "absent" and y.get("left") != "absent", f"{name}: removed row is left-sided")
        first = c.diff(binary, 1, 2, "--output", "json").stdout
        check(first == c.diff(binary, 1, 2, "--output", "json").stdout, f"{name}: compatible output is deterministic")

    both(compatible_rows)
    check(snapshot(c.store) == before, "compatible compare wrote nothing")
    if len(check_modes.given((DEBUG, SPEED))) > 1:
        check(c.diff(DEBUG, 1, 2, "--output", "json").stdout == c.diff(SPEED, 1, 2, "--output", "json").stdout,
              "debug and speed builds agree on the compatible report")

    # ---- incompatible definitions ---------------------------------------
    c = Case()
    check(c.run_id(DEBUG, 1, LINEAR).returncode == 0 and c.run_id(DEBUG, 2, OTHER).returncode == 0, "incompatible runs")
    before = snapshot(c.store)

    def incompatible(name, binary):
        r = c.diff(binary, 1, 2, "--output", "json")
        d = (parse(r.stdout) or {}).get("diff", {})
        check(r.returncode == 0 and d.get("compatible") is False and d.get("equal") is False, f"{name}: incompatible")
        check(d.get("unchanged") is None and d.get("added") is None and d.get("removed") is None and d.get("changed") is None,
              f"{name}: incompatible counts are null")
        check(SENTINEL not in r.stdout, f"{name}: no source text in the report")

    both(incompatible)
    check(snapshot(c.store) == before, "incompatible compare wrote nothing")

    # ---- same definition, changed result, policy-only difference --------
    c = Case()
    check(c.agent_run(1, "green").returncode == 0 and c.agent_run(2, "greed").returncode == 0, "agent runs")
    check(c.agent_run(3, "green", "--model", "other-model").returncode == 0, "policy run")
    before = snapshot(c.store)

    def semantic(name, binary):
        r = c.diff(binary, 1, 2, "--output", "json")
        d = (parse(r.stdout) or {}).get("diff", {})
        check(r.returncode == 0 and d.get("equal") is False and d.get("compatible") is True
              and counts(d) is not None and counts(d)[2] >= 1,
              f"{name}: same-size changed result is different: {r.stdout!r} {r.stderr!r}")
        check("green" not in r.stdout and "greed" not in r.stdout, f"{name}: no payload text")
        p = parse(c.diff(binary, 1, 3, "--output", "json").stdout)
        pd = (p or {}).get("diff", {})
        check(pd.get("equal") is False and pd.get("policyChanged") is True, f"{name}: policy-only difference")

    both(semantic)
    check(snapshot(c.store) == before, "semantic compare wrote nothing")

    # ---- usage, unavailable, stale, malformed ---------------------------
    c = Case()
    check(c.run_id(DEBUG, 1, LINEAR).returncode == 0, "base run")
    for args in (["session", "diff"], ["session", "diff", "1"], ["session", "diff", "1", "2"],
                 ["session", "diff", "1", "2", "--store"], ["session", "diff", "01", "2", "--store", str(c.store)],
                 ["session", "diff", "1", "2", "--store", str(c.store), "--output", "xml"],
                 ["session", "diff", "1", "2", "--store", str(c.store), "extra"],
                 ["session", "diff", "1", "2", "--store", "relative"]):
        r = subprocess.run([DEBUG, *args], capture_output=True, text=True, env=ENV, timeout=30)
        check(r.returncode == 2 and r.stdout == "", f"usage {args[2:]}: {r.returncode} {r.stderr!r}")
    refused(c.diff(DEBUG, 1, 9), "missing right run")
    refused(c.diff(DEBUG, 9, 1), "missing left run")
    refused(c.diff(DEBUG, 1, 1, store=c.dir / "missing"), "missing store")
    check(journal(c.store, 1) is not None, "journal found")
    c2 = Case()
    check(c2.run_id(DEBUG, 1, LINEAR).returncode == 0 and c2.run_id(DEBUG, 2, LINEAR).returncode == 0, "mutation runs")
    j2 = journal(c2.store, 2)
    data = j2.read_bytes()
    j2.write_bytes(data[:-1])
    before = snapshot(c2.store)
    refused(c2.diff(DEBUG, 1, 2), "truncated journal")
    refused(c2.diff(DEBUG, 2, 2), "truncated journal self")
    j2.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
    before = snapshot(c2.store)
    refused(c2.diff(DEBUG, 1, 2), "flipped journal byte")
    check(snapshot(c2.store) == before, "rejected compare wrote nothing")
    j2.write_bytes(data)
    check(c2.diff(DEBUG, 1, 2).returncode == 0, "restored journal compares again")
    # Staging left in a host directory is unclean.
    host = next(p for p in c2.store.iterdir() if p.is_dir())
    (host / "t-stale").write_text("x")
    refused(c2.diff(DEBUG, 1, 2), "staging file present")
    (host / "t-stale").unlink()

    # ---- busy live writer and nonterminal head --------------------------
    c = Case()
    c.script([{"prompt": "ask", "action": "gate", "key": "K", "text": "green"}])
    check(c.run_id(DEBUG, 1, LINEAR).returncode == 0, "base for busy")
    ff = c.write_wf(CHAIN, "busy.json")
    p = subprocess.Popen([DEBUG, "workflow", "run", "--store", str(c.store), "--run-id", "2", *c.grant(), str(ff)],
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=ENV, start_new_session=True)
    procs.append(p)
    if check(wait_for(c.home / "launch-K"), "writer reaches its gate"):
        before = snapshot(c.store)
        refused(c.diff(DEBUG, 1, 2), "live writer holds the owner lock")
        check(snapshot(c.store) == before, "busy compare wrote nothing")
        kill_group(p)
        (c.home / "release-K").touch()
        r = c.diff(DEBUG, 1, 2, "--output", "json")
        d = parse(r.stdout) if r.returncode == 0 else None
        check(r.returncode == 1 or (d is not None and d["diff"]["right"]["terminal"] == "none"),
              f"killed writer leaves a rejected or nonterminal side: {r.returncode}")

    # ---- output errors ---------------------------------------------------
    c = Case()
    check(c.run_id(DEBUG, 1, FANOUT2).returncode == 0, "output fixture")
    before = snapshot(c.store)
    # A read-only descriptor makes every stdout write fail with EBADF on any host.
    unwritable = c.dir / "unwritable-stdout"
    unwritable.write_bytes(b"")
    with open(unwritable, "rb") as full:
        r = subprocess.run([DEBUG, "session", "diff", "1", "1", "--store", str(c.store), "--output", "json"],
                           stdout=full, stderr=subprocess.PIPE, text=True, env=ENV, timeout=30)
    check(r.returncode != 0, f"a failed stdout write is not success: {r.returncode}")
    rd, wr = os.pipe()
    os.close(rd)
    r = subprocess.run([DEBUG, "session", "diff", "1", "1", "--store", str(c.store)], stdout=wr,
                       stderr=subprocess.PIPE, text=True, env=ENV, timeout=30)
    os.close(wr)
    check(r.returncode != 0, f"a closed pipe is not success: {r.returncode}")
    check(snapshot(c.store) == before, "output failures wrote nothing")

    # ---- races through the barrier build --------------------------------
    for point, mutate in (("after-collect", "bytes"), ("before-fence", "bytes"), ("after-left", "bytes"),
                          ("before-fence", "replace")):
        c = Case()
        check(c.run_id(DEBUG, 1, LINEAR).returncode == 0 and c.run_id(DEBUG, 2, LINEAR).returncode == 0, "race fixtures")
        gate = c.dir / "barrier"
        p = barrier_start(gate, point, "1", "2", "--store", str(c.store), "--output", "json")
        if not check(wait_for(gate / f"reached-{point}"), f"barrier {point}/{mutate} reached"):
            kill_group(p)
            continue
        try:
            j = journal(c.store, 2 if point != "after-left" else 1)
            old = j.read_bytes()
            if mutate == "bytes":
                j.write_bytes(old[:-1] + bytes([old[-1] ^ 1]))
            else:
                tmp = j.with_name("journal.swap")
                tmp.write_bytes(old)
                os.replace(tmp, j)
        finally:
            (gate / f"release-{point}").touch()
        out, errs = p.communicate(timeout=60)
        check(p.returncode == 1 and out == "" and errs == FIXED_ERR,
              f"race {point}/{mutate}: moved input is rejected without output: {p.returncode} {out!r} {errs!r}")

    # An unmoved barrier run still publishes after release.
    c = Case()
    check(c.run_id(DEBUG, 1, LINEAR).returncode == 0 and c.run_id(DEBUG, 2, LINEAR).returncode == 0, "calm fixtures")
    gate = c.dir / "barrier"
    gate.mkdir()
    for point in POINTS:
        (gate / f"release-{point}").touch()
    r = subprocess.run([BARRIER, "session", "diff", "1", "2", "--store", str(c.store), "--output", "json"],
                       capture_output=True, text=True, env={**ENV, "NOKO_DIFF_BARRIER": str(gate)}, timeout=60)
    check(r.returncode == 0 and (parse(r.stdout) or {}).get("diff", {}).get("equal") is True,
          f"calm barrier run publishes: {r.returncode} {r.stderr!r}")

    # A writer cannot start while a confirmed comparison holds the shared lock.
    c = Case()
    check(c.run_id(DEBUG, 1, LINEAR).returncode == 0, "writer-block base")
    gate = c.dir / "barrier"
    p = barrier_start(gate, "after-collect", "1", "1", "--store", str(c.store))
    if check(wait_for(gate / "reached-after-collect"), "diff holds at collect"):
        try:
            w = c.run_id(DEBUG, 2, LINEAR)
            check(w.returncode != 0, f"a writer is refused while diff holds the lock: {w.returncode}")
        finally:
            (gate / "release-after-collect").touch()
        out, errs = p.communicate(timeout=60)
        check(p.returncode == 0, f"diff completes after the refused writer: {p.returncode} {errs!r}")
    else:
        kill_group(p)


def cleanup():
    for case in WORK.iterdir():
        for release in (case / "home").glob("release-*") if (case / "home").is_dir() else []:
            release.touch(exist_ok=True)
    for p in procs:
        kill_group(p)


def main():
    try:
        main_cases()
    finally:
        cleanup()
    print(f"checked={checked} failures={len(failures)}")
    if failures:
        for f in failures:
            print(f"FAIL: {f}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
