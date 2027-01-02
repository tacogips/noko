"""Fast checks and negative controls of the history batch scheduler.

`run` is called by history_replay_check.py. The real replay binary runs a small
directed set through both schedules whatever the load. The controls use a fake
worker run by this interpreter; no control can certify a real replay.
"""
import io
import json
import math
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import scheduler as s

FAKE = r"""
import json, os, signal, sys, time
spec, traces = json.loads(sys.argv[1]), sys.argv[2:]
do = spec.get(traces[0], {})
root = os.environ["HISTORY_FIXTURES"]
assert os.environ["TMPDIR"] == os.environ["TMP"] == os.environ["TEMP"] == os.path.dirname(root)
assert all(os.path.islink(os.path.join(root, "fx1", n)) for n in ("rid", "grant", "log", "expected"))
if "pids" in do:
    open(os.path.join(do["pids"], str(os.getpid())), "x").close()
# Fails on a root that a sibling or an earlier dispatch already dirtied.
open(os.path.join(root, "fx1", "store", "dirty"), "x").close()
if "append" in do:
    with open(do["append"], "a") as log:
        log.write("launch\n")
if "replace" in do:  # the same bytes in another file
    with open(do["replace"], "rb") as old, open(do["replace"] + ".new", "xb") as new:
        new.write(old.read())
    os.replace(do["replace"] + ".new", do["replace"])
if "remove" in do:
    os.unlink(do["remove"])
if "chmod" in do:
    os.chmod(do["chmod"], 0)
if "signal" in do:
    os.kill(os.getpid(), do["signal"])
if "wait" in do:
    while not os.path.exists(do["wait"]):
        time.sleep(0.01)
if do.get("hang"):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
if "ready" in do:
    open(do["ready"], "x").close()
if "parent" in do:
    os.kill(os.getppid(), do["parent"])
if do.get("hang"):
    time.sleep(600)
sys.stdout.write(do.get("out", f"Replayed {len(traces)} traces (profile-history) leaks=0 bad_frees=0\n"))
sys.stderr.write(do.get("err", ""))
sys.exit(do.get("code", 0))
"""


def need(cond, what):
    if not cond:
        sys.exit(f"FAIL: scheduler: {what}")


def gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


def report_line(count):
    return f"Replayed {count} traces (profile-history) leaks=0 bad_frees=0\n".encode()


def check_partition():
    for size in range(1001):
        argv = [f"{i}.itf.json" for i in range(size)]
        for workers in (1, 2):
            if size == 0:
                try:
                    s.split(argv, workers)
                except ValueError:
                    continue
                need(False, "empty argv accepted")
            chunks = s.split(argv, workers)
            need([a for chunk in chunks for a in chunk] == argv, f"order or coverage at {size}")
            need(len(chunks) == (1 if size == 1 else workers) and all(chunks), f"slice count at {size}")
            need(max(map(len, chunks)) - min(map(len, chunks)) <= 1, f"balance at {size}")


def check_decision():
    cases = (((4.0, 8), 2), ((3.999, 8), 2), ((4.001, 8), 1), ((0, 2), 2), ((1.0, 2), 2), ((1.01, 2), 1),
             ((0.0, 1), 1), ((0.0, 512), 2), ((256.0, 512), 2), ((257.0, 512), 1), ((None, 8), 1),
             ((0.0, None), 1), ((math.nan, 8), 1), ((math.inf, 8), 1), ((-1.0, 8), 1), ((0.0, 0), 1))
    for (load, cpus), want in cases:
        need(s.choose_workers(load, cpus) == want, f"decision for load={load} cpus={cpus}")

    def broken():
        raise OSError("unavailable")

    need(s.measure(broken, lambda: 8) == (None, 8), "unavailable load")
    need(s.measure(lambda: (1.0, 2.0, 3.0), broken) == (1.0, None), "unavailable capacity")


def check_validation():
    argv = ["a", "b", "c"]
    slices = s.split(argv, 2)
    first, second = (0, 0, report_line(1), b""), (1, 0, report_line(2), b"")
    refusals = b"noko: workflow status: busy\nnoko: workflow resume: not_found\nnoko: workflow cancel: busy\n"
    need(not s.validate(argv, slices, [second, first]), "a valid batch was rejected")
    need(not s.validate(argv, slices, [(0, 0, report_line(1), refusals), second]), "refusal lines were rejected")
    bad = {
        "wrong count": [first, (1, 0, report_line(1), b"")],
        "compensating counts": [(0, 0, report_line(2), b""), (1, 0, report_line(1), b"")],
        "missing result": [first],
        "duplicate result": [first, first],
        "extra result": [first, second, second],
        "stray stdout": [first, (1, 0, report_line(2) + b"x", b"")],
        "absent stdout": [first, (1, 0, b"", b"")],
        "partial stdout": [first, (1, 0, report_line(2)[:-1], b"")],
        "leak": [first, (1, 0, report_line(2).replace(b"leaks=0", b"leaks=1"), b"")],
        "bad free": [first, (1, 0, report_line(2).replace(b"bad_frees=0", b"bad_frees=1"), b"")],
        "nonzero exit": [first, (1, 3, report_line(2), b"")],
    }
    for text in (b"memory error: 1 leaked allocations, 0 bad frees\n", b"usage: runner TRACE...\n",
                 b"x.itf.json step 1 action status kind STATE_MISMATCH\n", b"stray\n",
                 b"noko: workflow run: busy\n", b"noko: workflow status: busy",
                 b"noko: workflow status: busy extra\n", b"\n"):
        bad[f"stderr {text!r}"] = [first, (1, 0, report_line(2), text)]
        bad[f"mixed stderr {text!r}"] = [first, (1, 0, report_line(2), refusals + text)]
    for name, results in bad.items():
        need(s.validate(argv, slices, results), f"accepted {name}")
    need(s.validate(argv, [["a"], ["c"]], [first, (1, 0, report_line(1), b"")]), "accepted an incomplete partition")


def fake_pristine(base, log):
    pristine = base / "pristine"
    for name in s.FIXTURES:
        (pristine / name / "store").mkdir(parents=True)
        (pristine / name / "log").write_text(str(log))
        for other in ("rid", "grant", "expected"):
            (pristine / name / other).write_text(other)
    return pristine


def check_processes(base):
    log = base / "launches.log"
    pristine = fake_pristine(base, log)
    fake = base / "fake.py"
    fake.write_text(FAKE)
    argv = ["a", "b", "c", "d", "e"]  # slices a b | c d e

    def batch(spec, workers=2, seconds=60, source=pristine, **kw):
        command = [sys.executable, "-I", "-B", str(fake), json.dumps(spec)]
        with s.private_run() as run:
            report = s.run_batch(command, source, argv, base, run.path, workers, s.clock() + seconds, grace=0.5, **kw)
            need(all(map(gone, report["pids"])), f"a worker survived {spec}")
            need(not list(pristine.glob("*/store/*")), "pristine fixtures were modified")
            need(all(run.path in root.parents for root in report["roots"]), "fixtures outside the private run")
        need(not os.path.lexists(run.path), f"private run retained after {spec}")
        return report

    for _ in range(2):  # the second dispatch must not see the first one's writes
        report = batch({})
        need(not report["errors"] and len(set(report["roots"])) == 2, f"fake batch: {report['errors']}")
        need([a[5:] for a in report["argv"]] == [["a", "b"], ["c", "d", "e"]], "worker argv")

    failure = {"code": 1, "out": "", "err": "first\n"}
    for name, spec in (("failure", {"c": failure, "a": {"hang": True}}),
                       ("bad output", {"a": {"out": ""}, "c": {"hang": True}}),
                       ("signal", {"c": {"signal": 9}, "a": {"hang": True}})):
        started = s.clock()
        report = batch(spec)
        need(report["errors"] and len(report["argv"]) == 2 and s.clock() - started < 30,
             f"{name}: sibling not stopped or retried")

    report = batch({"a": failure, "c": {"code": 1, "out": "", "err": "second\n"}})
    out, err = io.BytesIO(), io.BytesIO()
    report["results"] = [(0, 1, b"", b"first\n"), (1, 1, b"", b"second\n")]
    s.relay(report, out, err)
    need(err.getvalue().startswith(b"first\nsecond\nhistory batch failed: "), "diagnostics out of slice order")

    report = batch({"a": {"hang": True}, "c": {"hang": True}}, seconds=5)
    need("deadline exceeded" in report["errors"], "timeout not reported")
    report = batch({"a": {"hang": True}}, cancelled=lambda: True)
    need(report["errors"] and not report["pids"], "cancelled batch spawned")
    calls = []
    report = batch({"a": {"hang": True}, "c": {"hang": True}}, cancelled=lambda: calls.append(1) or len(calls) > 2)
    need("cancelled" in report["errors"] and len(report["pids"]) == 2, "cancellation not reported")

    spawned = []

    def second_spawn_fails(*args, **kw):
        if spawned:
            raise OSError("injected spawn failure")
        spawned.append(subprocess.Popen(*args, **kw))
        return spawned[0]

    report = batch({"a": {"hang": True}}, spawn=second_spawn_fails)
    need(any("injected spawn failure" in e for e in report["errors"]), "spawn failure not reported")
    need(spawned[0].returncode is not None, "live sibling of a failed spawn was not reaped")

    partial = base / "partial"
    shutil.copytree(pristine, partial, symlinks=True)
    (partial / s.FIXTURES[-1] / "store").rmdir()
    report = batch({}, source=partial)
    need(report["errors"] and not report["pids"], "a partial copy was replayed")

    try:
        with s.private_run() as run:
            command = [sys.executable, "-I", "-B", str(fake),
                       json.dumps({"a": {"parent": signal.SIGTERM, "hang": True}, "c": {"hang": True}})]
            report = s.run_batch(command, pristine, argv, base, run.path, 2, s.clock() + 60, grace=0.5,
                                 cancelled=run.cancelled)
            need(report["errors"] and all(map(gone, report["pids"])), "interrupted replay")
    except SystemExit as stopped:
        need("interrupted by signal" in str(stopped), f"replay interruption: {stopped}")
    else:
        need(False, "an interrupted replay returned")
    need(not os.path.lexists(run.path), "private run retained after an interrupted replay")

    def log_rejected(report, what):
        need(any("launch log" in e for e in report["errors"]), f"{what} accepted: {report['errors']}")

    log_rejected(batch({"a": {"append": str(log)}}), "absent to present")
    log_rejected(batch({"a": {"append": str(log)}}, workers=1), "serial append")
    log_rejected(batch({"c": {"append": str(log)}}), "second worker append")
    log_rejected(batch({"a": {"replace": str(log)}}), "replacement with equal bytes")
    log_rejected(batch({"c": {"remove": str(log)}}), "removal")
    log.write_text("launch\n")
    log_rejected(batch({"a": {"chmod": str(log)}}), "unreadable after")
    report = batch({})
    need(report["errors"] and not report["pids"], "unreadable log accepted before spawning")
    log.unlink()
    log.mkdir()
    need(batch({})["errors"], "a directory accepted as launch log")
    log.rmdir()


def check_group(base):
    pidfile = base / "grandchild"
    leader = ("import subprocess,sys,time;from pathlib import Path;"
              "p=subprocess.Popen([sys.executable,'-I','-c','import time;time.sleep(600)']);"
              "Path(sys.argv[1]).write_text(str(p.pid));time.sleep(600)")
    code, _, _ = s.run_group([sys.executable, "-I", "-B", "-c", leader, pidfile], dict(os.environ), base, 5, base,
                             grace=2)
    need(code is None, "group timeout not reported")
    pid, end = int(pidfile.read_text()), s.clock() + 10
    while not gone(pid) and s.clock() < end:
        time.sleep(0.02)
    need(gone(pid), "a grandchild survived the group cleanup")


def check_interrupt(base):
    """A signal to the check stops the whole group and fails the check."""
    pidfile = base / "interrupted-grandchild"
    leader = ("import os,signal,subprocess,sys,time;from pathlib import Path;"
              "p=subprocess.Popen([sys.executable,'-I','-c','import time;time.sleep(600)']);"
              "Path(sys.argv[1]).write_text(str(p.pid));os.kill(os.getppid(),signal.SIGTERM);time.sleep(600)")
    previous = [signal.getsignal(n) for n in s.SIGNALS]
    started = s.clock()
    try:
        with s.private_run() as run:
            s.run_group([sys.executable, "-I", "-B", "-c", leader, pidfile], dict(os.environ), base, 60, base,
                        grace=2)
    except SystemExit as stopped:
        need("interrupted by signal" in str(stopped), f"interruption not reported: {stopped}")
    else:
        need(False, "an interrupted group run returned")
    need(s.clock() - started < 45, "interruption waited for the timeout")
    need([signal.getsignal(n) for n in s.SIGNALS] == previous, "signal handlers not restored")
    pid, end = int(pidfile.read_text()), s.clock() + 10
    while not gone(pid) and s.clock() < end:
        time.sleep(0.02)
    need(gone(pid), "a grandchild survived the interrupted group")
    need(not os.path.lexists(run.path), "private run retained after an interrupted group")


def wait_gone(pids):
    end = s.clock() + 10
    while not all(map(gone, pids)) and s.clock() < end:
        time.sleep(0.02)
    return all(map(gone, pids))


def make_sentinel(base, name):
    sentinel = base / name
    sentinel.mkdir()
    (sentinel / "keep").write_text("keep")
    return sentinel


def intact(sentinel):
    return [p.name for p in sentinel.iterdir()] == ["keep"] and (sentinel / "keep").read_text() == "keep"


# A scheduler that the test can kill while its workers live.
SCHEDULER_LEADER = """
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import scheduler as s
fake, spec, pristine, work, private = sys.argv[2:]
s.run_batch([sys.executable, "-I", "-B", fake, spec], Path(pristine), ["a", "b", "c", "d"], Path(work),
            Path(private), 2, s.clock() + 60)
"""

# A leader that exits while its child ignores TERM.
EARLY_LEADER = """
import os, subprocess, sys, time
child = ("import os,signal,sys,time;signal.signal(signal.SIGTERM,signal.SIG_IGN);"
         "open(os.path.join(sys.argv[1],str(os.getpid())),'x').close();time.sleep(600)")
subprocess.Popen([sys.executable, "-I", "-c", child, sys.argv[1]])
while not os.listdir(sys.argv[1]):
    time.sleep(0.01)
"""


def check_forced_cleanup(base):
    """Orphaned workers are stopped before their stores are removed."""
    area = base / "forced"
    area.mkdir()
    pristine = fake_pristine(area, area / "launches.log")
    fake = area / "fake.py"
    fake.write_text(FAKE)
    sentinel = make_sentinel(area, "sentinel")

    pids, ready = area / "killed-pids", area / "ready"
    pids.mkdir()
    spec = json.dumps({"a": {"pids": str(pids), "ready": str(ready), "hang": True},
                       "c": {"pids": str(pids), "wait": str(ready), "parent": signal.SIGKILL, "hang": True}})
    with s.private_run() as run:
        (run.path / "link").symlink_to(sentinel)
        code, _, err = s.run_group([sys.executable, "-I", "-B", "-c", SCHEDULER_LEADER, Path(s.__file__).parent,
                                    fake, spec, pristine, area, run.path], dict(os.environ), area, 60, area, grace=1)
        need(code == -signal.SIGKILL, f"the scheduler was not killed: {code} {err}")
        workers = [int(p.name) for p in pids.iterdir()]
        need(len(workers) == 2 and wait_gone(workers), "a worker survived its killed scheduler")
        need(len(list(run.path.glob("batch-*/worker*/fixtures/fx1/store/dirty"))) == 2, "no live worker stores")
    need(not os.path.lexists(run.path), "private run retained after a killed scheduler")
    need(intact(sentinel), "cleanup followed a link")
    need(len(list(area.glob("dispatch-*/worker*/stderr"))) == 2, "failure evidence was not retained")

    early = area / "early-pids"
    early.mkdir()
    with s.private_run() as run:
        code, _, err = s.run_group([sys.executable, "-I", "-B", "-c", EARLY_LEADER, early], dict(os.environ), area,
                                   60, area, grace=1)
        need(code == 0, f"early leader: {code} {err}")
        need(wait_gone([int(p.name) for p in early.iterdir()]), "a child survived its early leader")
    need(not os.path.lexists(run.path), "private run retained after an early leader exit")


def check_survivors(base):
    """A group that cannot be confirmed gone fails the check and keeps its run."""
    real = s.group_alive
    previous = [signal.getsignal(n) for n in s.SIGNALS]
    s.group_alive = lambda pgid: True  # injected: the shutdown is never confirmed
    try:
        with s.private_run() as run:
            s.run_group([sys.executable, "-I", "-B", "-c", "pass"], dict(os.environ), base, 30, base, grace=0.1)
    except s.Survivors:
        need(run.path.is_dir(), "a run with an unconfirmed group was removed")
    else:
        need(False, "an unconfirmed group shutdown was accepted")
    finally:
        s.group_alive = real
    need([signal.getsignal(n) for n in s.SIGNALS] == previous, "signal handlers not restored after survivors")
    run.path.rmdir()


def check_ownership(base):
    """Placement rejections, interrupted setup and cleanup failures."""
    sentinel = make_sentinel(base, "outside")

    def fake(outputs):
        def command(args, env):
            if args[0] not in outputs:
                return s.run_command(args, env)
            code, out = outputs[args[0]]
            return subprocess.CompletedProcess(args, code, out, "")
        return command

    def refused(outputs, what):
        try:
            with s.private_run(fake(outputs)):
                need(False, f"accepted {what}")
        except (OSError, ValueError):
            pass

    with s.private_run() as holder:
        def directory(name, mode=0o700):
            path = holder.path / name
            path.mkdir()
            path.chmod(mode)
            return path

        directory("open", 0o777)
        good = directory("base")
        link = holder.path / "base-link"
        link.symlink_to(good)
        for code, out in ((1, f"{good}\n"), (0, ""), (0, "\n"), (0, f"{good}\n{good}\n"), (0, "relative\n"),
                          (0, "/\n"), (0, f"{directory('shared', 0o755)}\n"), (0, f"{directory('open/child')}\n")):
            refused({"getconf": (code, out)}, f"user temporary directory {code} {out!r}")

        found = {"getconf": (0, f"{good}\n")}
        root = s.checkout_root(good)
        for name, output in (("helper failure", (1, f"{root}\n")), ("empty helper result", (0, "")),
                             ("foreign helper result", (0, f"{sentinel}\n"))):
            refused(dict(found, python3=output), name)
        for name, output in (("mktemp failure", (1, "")), ("foreign run", (0, f"{sentinel}\n")),
                             ("absent run", (0, f"{root}/run.AAAAAAAA\n"))):
            refused(dict(found, mktemp=output), name)

        # A link to the base resolves to it, then the real helper and mktemp run.
        with s.private_run(fake({"getconf": (0, f"{link}\n")})) as run:
            need(run.path.parent == root, "run outside the resolved base")
        need(not os.path.lexists(run.path) and root.is_dir(), "wrong directory removed")

        escaped = directory("escaped")
        (escaped / "odin").symlink_to(sentinel)
        refused({"getconf": (0, f"{escaped}\n")}, "a linked build root")
        linked = directory("linked")
        (linked / "odin").mkdir()
        s.checkout_root(linked).symlink_to(sentinel)
        refused({"getconf": (0, f"{linked}\n")}, "a linked checkout directory")
        need(intact(sentinel), "a rejected link was used")

    made = []

    def interrupted(args, env):
        done = s.run_command(args, env)
        if args[0] == "mktemp":
            made.append(Path(done.stdout.strip()))
            os.kill(os.getpid(), signal.SIGTERM)
        return done

    try:
        with s.private_run(interrupted):
            need(False, "an interrupted setup ran its body")
    except SystemExit as stopped:
        need("interrupted by signal" in str(stopped), f"setup interruption: {stopped}")
    need(len(made) == 1 and not os.path.lexists(made[0]), "private run retained after an interrupted setup")

    try:
        with s.private_run() as run:
            aside = run.path.with_name(run.path.name + ".aside")
            run.path.rename(aside)
            run.path.mkdir(mode=0o700)
            (run.path / "keep").write_text("keep")
    except RuntimeError:
        need(intact(run.path), "a replacement directory was modified")
    else:
        need(False, "a replaced run was removed")
    shutil.rmtree(run.path)  # both made above
    shutil.rmtree(aside)

    try:
        with s.private_run() as run:
            raise s.Survivors("injected")
    except s.Survivors:
        need(run.path.is_dir(), "a run with survivors was removed")
    else:
        need(False, "survivors were not reported")
    run.path.rmdir()


def check_placement(private, pristine, report, envs):
    """Live private paths of a finished real batch, before the run is removed."""
    need(not report["dispatch"].is_relative_to(private), "output files placed in the private run")
    for path in (private, *report["roots"]):
        info = os.lstat(path)
        need(info.st_uid == os.getuid() and info.st_mode & 0o777 == 0o700, f"not private: {path}")
    stores = set()
    for root, env in zip(report["roots"], envs, strict=True):
        need(private in root.parents and env["HISTORY_FIXTURES"] == str(root), "worker fixture root")
        need(env["TMPDIR"] == env["TMP"] == env["TEMP"] == str(root.parent), "worker temporary directory")
        need(not {s.WORK_ENV, s.DEADLINE_ENV, s.RUN_ENV} & set(env), "scheduling settings reached a worker")
        captures = list(root.glob("*/capture"))
        need(captures and not any(p.is_symlink() for p in captures), "no local capture")
        for name in s.FIXTURES:
            need(not (root / name / "store").is_symlink(), "a store is a link")
            info = os.stat(root / name / "store")
            stores.add((info.st_dev, info.st_ino))
            for linked in s.LINKED:
                path = root / name / linked
                need(path.is_symlink() and path.resolve() == (pristine / name / linked).resolve(),
                     f"{linked} is not bound to pristine")
    need(len(stores) == len(report["roots"]) * len(s.FIXTURES), "stores are not independent")
    need(not list(pristine.glob("*/capture")), "a worker captured into pristine")


def check_real(base, binary, pristine, traces):
    """The same odd directed set through both real schedules, then a real failure."""
    need(len(traces) % 2 == 1 and len(traces) > 2, "the directed set must be odd")
    for workers in (1, 2):
        envs = []

        def spawn(*args, **kw):
            envs.append(kw["env"])
            return subprocess.Popen(*args, **kw)

        with s.private_run() as run:
            report = s.run_batch([binary], pristine, traces, base, run.path, workers, s.clock() + 600,
                                 cancelled=run.cancelled, spawn=spawn)
            check_placement(run.path, pristine, report, envs)
        need(not os.path.lexists(run.path), "private run retained after a real batch")
        need(not report["errors"], f"real {workers}-worker batch: {report['errors']} {report['results']}")
        need(len(report["slices"]) == workers and len(set(report["roots"])) == workers, "real slices or roots")
        need([a[1:] for a in report["argv"]] == [[str(t) for t in chunk] for chunk in s.split(traces, workers)],
             "real worker argv")
        need(any(err for _, _, _, err in report["results"]), "the directed set exercised no real refusal")
    wrong = base / "wrong"
    shutil.copytree(pristine, wrong, symlinks=True)
    for name in s.FIXTURES:
        (wrong / name / "expected").write_text("not the view\n")
    with s.private_run() as run:
        report = s.run_batch([binary], wrong, traces, base, run.path, 2, s.clock() + 600, cancelled=run.cancelled)
    need(not os.path.lexists(run.path) and report["dispatch"].is_dir(), "real failure: cleanup or evidence")
    need(any(b"kind STATE_MISMATCH" in err for _, _, _, err in report["results"]) and report["errors"],
         "a real failing trace was accepted")


def check_entry(base, private, traces):
    """The script entry refuses a missing context and any batch but 1,000 distinct existing traces."""
    script = [sys.executable, "-I", "-B", s.__file__]
    bare = {k: v for k, v in os.environ.items() if k not in (s.WORK_ENV, s.DEADLINE_ENV)}
    (base / "history-replay").touch()
    (base / "pristine").mkdir(exist_ok=True)
    owned = dict(bare, **{s.WORK_ENV: str(base), s.DEADLINE_ENV: str(s.clock() + 60)})

    def refused(env, argv, why):
        done = subprocess.run([*script, *map(str, argv)], capture_output=True, env=env, timeout=60)
        need(done.returncode != 0 and why in done.stderr and b"history batch ok" not in done.stdout,
             f"the entry did not refuse with {why!r}: {done.returncode} {done.stderr[:500]!r}")

    refused(bare, traces, b"must supply its work directory")
    refused(owned, traces, b"must supply its work directory")  # no private run
    refused(dict(owned, **{s.RUN_ENV: str(base)}), traces, b"invalid private run")
    owned[s.RUN_ENV] = str(private)
    batch = b"expected 1000 distinct existing ITF traces"
    refused(owned, traces, batch)
    real = []
    for index in range(s.BATCH):
        real.append(f"{index}.itf.json")
        (base / real[-1]).touch()
    paths = [base / name for name in real]
    refused(owned, [*paths[:-1], paths[0]], batch)  # one duplicate
    refused(owned, [*paths[:-1], base / "absent.itf.json"], batch)
    refused(owned, [*paths[:-1], base / "history-replay"], batch)  # not an ITF name
    refused(owned, [*paths, traces[0]], batch)  # one too many


def run(work, binary, pristine, traces):
    check_partition()
    check_decision()
    check_validation()
    base = Path(tempfile.mkdtemp(prefix="scheduler-", dir=work))
    check_processes(base)
    check_group(base)
    check_interrupt(base)
    check_forced_cleanup(base)
    check_survivors(base)
    check_ownership(base)
    check_real(base, binary, pristine, traces)
    with s.private_run() as entry:
        check_entry(base, entry.path, traces)
    print("ok: history batch scheduler", flush=True)
