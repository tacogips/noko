#!/usr/bin/env python3
"""Run independent Noko features concurrently, each in a private checkout.

All candidates come from one committed local HEAD. Every job is a foreground
`features.py --run` child with its own checkout, Raven output and scratch. The
tool never retries, stages, commits, merges or edits the source checkout.
"""
import argparse
import concurrent.futures
import importlib.util
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
import features as feature_catalog  # noqa: E402

DEFAULT_JOBS = 2
MAX_LOAD_CHARS = 32
POLL_SECONDS = 0.2
MAX_DEPTH = 8
TOOLING = ("scripts/migration/features.py", "scripts/migration/run_workflow.py",
           "scripts/migration/durable.py", "scripts/check-workflow-roles.py",
           "scripts/odin_paths.py")
TEMPLATE = Path(".riela/workflows/noko-flowrun")
PREPARE_CODE = """
import os, sys, tempfile
from pathlib import Path
root = Path.cwd()
sys.path.insert(0, "scripts/migration")
import features
name = sys.argv[1]
features.prepare_output(root)
print("RAVEN", os.path.realpath(root / ".raven"), flush=True)
run = Path(tempfile.mkdtemp(prefix=name + ".prepare.", dir=features.features_dir(root)))
base = features.materialize(name, run / "definitions", run, root)
features.validate_bundle(name, base)
print("BUNDLE", base, flush=True)
"""


class Failure(Exception):
    """A request or isolation invariant failed."""


def git(*args, cwd, raw=False):
    done = subprocess.run(["git", *args], cwd=cwd, stdin=subprocess.DEVNULL, capture_output=True,
                          env=dict(os.environ, GIT_TERMINAL_PROMPT="0"))
    if done.returncode:
        raise Failure(f"git {args[0]} failed in {cwd}: {done.stderr.decode(errors='replace').strip()}")
    return done.stdout if raw else done.stdout.decode().strip()


def inside(path, parent):
    path, parent = os.path.realpath(path), os.path.realpath(parent)
    return path == parent or path.startswith(parent + os.sep)


# Request validation, before any allocation.

class Once(argparse.Action):
    def __call__(self, parser, ns, values, option=None):
        if getattr(ns, self.dest):
            parser.error(f"{option} given more than once")
        setattr(ns, self.dest, True if self.nargs == 0 else values)


def parse_jobs(text):
    if not re.fullmatch(r"[1-9][0-9]{0,3}", text):
        raise argparse.ArgumentTypeError(f"invalid jobs {text!r}, expected a positive integer")
    return int(text)


def parse_load_limit(text):
    if len(text) > MAX_LOAD_CHARS or not re.fullmatch(r"[0-9]+(?:\.[0-9]+)?", text):
        raise argparse.ArgumentTypeError(f"invalid load limit {text!r}, expected a positive decimal")
    value = float(text)
    if not math.isfinite(value) or value <= 0:
        raise argparse.ArgumentTypeError(f"invalid load limit {text!r}, expected a positive decimal")
    return value


def build_parser():
    parser = argparse.ArgumentParser(prog="parallel.py", description=__doc__, allow_abbrev=False)
    parser.add_argument("--jobs", type=parse_jobs, action=Once, default=None,
                        help=f"concurrent workers, default {DEFAULT_JOBS}, 1 serializes")
    parser.add_argument("--load-limit", type=parse_load_limit, action=Once, default=None, metavar="N",
                        help="admit one fewer new worker while the five-minute load average "
                             "exceeds N, --jobs stays the ceiling")
    parser.add_argument("--prepare-only", action=Once, nargs=0, default=False,
                        help="create and validate candidates without launching models")
    parser.add_argument("names", nargs="+", metavar="feature")
    return parser


def check_names(names, catalog):
    seen = set()
    for name in names:
        if name not in catalog:
            raise Failure(f"unknown feature {name!r}, choose from {', '.join(sorted(catalog))}")
        if name in seen:
            raise Failure(f"duplicate feature {name!r}")
        seen.add(name)


# Snapshot and candidate checkouts.

def snapshot(source):
    """Return the committed HEAD after checking the selected tooling matches it."""
    sha = git("rev-parse", "--verify", "-q", "HEAD^{commit}", cwd=source)
    for path in TOOLING:
        git("ls-files", "--error-unmatch", path, cwd=source)
    if git("diff", "--name-only", "HEAD", "--", *TOOLING, cwd=source):
        raise Failure("tooling differs from the committed HEAD")
    return sha


def pinned_python():
    """Interpreter argv for Noko code in a candidate.

    The Raven tooling needs tomllib. Use this interpreter when it has it. Otherwise
    hand off through the mise on PATH, which resolves the checkout's pinned python.
    """
    if importlib.util.find_spec("tomllib"):
        return [sys.executable, "-B"]
    mise = shutil.which("mise")
    if not mise:
        raise Failure("this python lacks tomllib and mise is not on PATH, "
                      "run with `mise exec -- python3 -B` instead")
    return [mise, "exec", "--", "python3", "-B"]


def build_dir(checkout, env=None):
    done = subprocess.run([sys.executable, "-B", "scripts/odin_paths.py"], cwd=checkout, env=env,
                          stdin=subprocess.DEVNULL, capture_output=True, text=True)
    if done.returncode or not done.stdout.strip():
        raise Failure(f"odin_paths.py failed in {checkout}: {done.stderr.strip()}")
    return Path(done.stdout.strip())


def gitlinks(repo, commit):
    out = git("ls-tree", "-rz", commit, cwd=repo, raw=True)
    for entry in filter(None, out.split(b"\0")):
        meta, path = entry.split(b"\t", 1)
        mode, _, sub = meta.decode().split(" ")
        if mode == "160000":
            yield os.fsdecode(path), sub


def clone_pinned(src, dest, commit, chain=()):
    """Clone src at commit into the fresh dest and recurse into pinned gitlinks locally."""
    src, dest = Path(src), Path(dest)
    real = os.path.realpath(src)
    if len(chain) > MAX_DEPTH or real in chain:
        raise Failure(f"submodule cycle or excessive depth at {src}")
    if not src.is_dir() or os.path.realpath(git("rev-parse", "--show-toplevel", cwd=src)) != real:
        raise Failure(f"{src} is not a local checkout of its own")
    try:
        git("cat-file", "-e", commit + "^{commit}", cwd=src)
    except Failure:
        raise Failure(f"pinned commit {commit} is missing from local {src}") from None
    if dest.exists() and (not dest.is_dir() or any(dest.iterdir())):
        raise Failure(f"destination {dest} is not fresh")
    git("clone", "--shared", "--no-checkout", "--no-tags", "--quiet", str(src), str(dest), cwd=src)
    git("checkout", "--detach", "--quiet", commit, cwd=dest)
    if git("rev-parse", "HEAD", cwd=dest) != commit:
        raise Failure(f"{dest} is not at {commit}")
    for path, sub in gitlinks(dest, commit):
        parts = Path(path).parts
        if Path(path).is_absolute() or ".." in parts or not parts:
            raise Failure(f"unsafe gitlink path {path!r}")
        if not inside(src / path, src) or not inside(dest / path, dest):
            raise Failure(f"gitlink {path!r} escapes its checkout")
        clone_pinned(src / path, dest / path, sub, chain + (real,))
    if git("status", "--porcelain", "--untracked-files=all", cwd=dest):
        raise Failure(f"{dest} is not clean")


def stage_template(source, workspace):
    """Stage only the offline workflow definition inputs omitted by Git."""
    src = source / TEMPLATE
    dst = workspace / TEMPLATE
    for directory in (src.parent.parent, src.parent, src, src / "nodes", src / "prompts"):
        if directory.is_symlink() or not directory.is_dir():
            raise Failure(f"missing or nonphysical workflow template directory {directory}")
    if os.path.lexists(dst) or any(path.is_symlink() for path in (dst.parent.parent, dst.parent)):
        raise Failure(f"workflow template destination is not unused: {dst}")

    definition = src / "workflow.json"
    if definition.is_symlink() or not definition.is_file():
        raise Failure(f"missing or nonphysical workflow template input {definition}")
    try:
        nodes = [Path(node["nodeFile"]) for node in json.loads(definition.read_text())["nodes"]]
    except (ValueError, KeyError, TypeError) as exc:
        raise Failure(f"invalid workflow template at {definition}: {exc}") from exc
    if not nodes or any(path.parent != Path("nodes") or path.suffix != ".json" for path in nodes):
        raise Failure(f"invalid workflow template node paths at {definition}")
    inputs = [Path("workflow.json"), Path("handoff.py"), Path("prompts/design-review.md"),
              Path("prompts/review.md"), *nodes]
    for path in inputs:
        if (src / path).is_symlink() or not (src / path).is_file():
            raise Failure(f"missing or nonphysical workflow template input {src / path}")
    dst.mkdir(parents=True)
    for path in inputs:
        output = dst / path
        output.parent.mkdir(exist_ok=True)
        shutil.copy2(src / path, output)


def child_env(candidate, scratch, root):
    """Scoped environment. HOME is untouched and trust covers only this private checkout."""
    trusted = os.pathsep.join(filter(None, [str(candidate), os.environ.get("MISE_TRUSTED_CONFIG_PATHS")]))
    return dict(os.environ, ODIN_BUILD_ROOT=str(root), TMPDIR=str(scratch), TMP=str(scratch),
                TEMP=str(scratch), MISE_TRUSTED_CONFIG_PATHS=trusted)


class Record:
    """Single writer of the batch record. Every transition is an atomic replace."""

    def __init__(self, path, base):
        self.path, self.lock = Path(path), threading.Lock()
        self.data = {"base": base, "features": {}}

    def set(self, feature=None, **fields):
        with self.lock:
            target = self.data["features"].setdefault(feature, {}) if feature else self.data
            target.update(fields)
            tmp = self.path.with_name(self.path.name + ".tmp")
            tmp.write_text(json.dumps(self.data, indent=2, sort_keys=True) + "\n")
            os.replace(tmp, self.path)

    def state(self, feature):
        return self.data["features"][feature].get("state")


def say(*parts):
    print(*parts, flush=True)


# Children.

def stop(proc):
    for sig, wait in ((signal.SIGTERM, 5), (signal.SIGKILL, None)):
        try:
            os.killpg(proc.pid, sig)
        except ProcessLookupError:
            pass
        try:
            proc.wait(timeout=wait)
            return
        except subprocess.TimeoutExpired:
            continue


def run_child(argv, cwd, env, out, err, cancel):
    """Foreground child in its own process group. Returns the exit code or None when cancelled."""
    with open(out, "xb") as o, open(err, "xb") as e:
        proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=o,
                                stderr=e, start_new_session=True)
        try:
            while True:
                try:
                    return proc.wait(timeout=0.1)
                except subprocess.TimeoutExpired:
                    if cancel.is_set():
                        stop(proc)
                        return None
        except BaseException:
            stop(proc)
            raise


def tagged(path, tag):
    for line in reversed(Path(path).read_text(errors="replace").splitlines()):
        if line.startswith(tag + " "):
            return line[len(tag) + 1:]
    return None


class Job:
    def __init__(self, name, batch, source, root):
        self.name = name
        self.dir = batch / name
        self.logs = self.dir / "logs"
        self.workspace = self.dir / "noko"
        self.source, self.root = source, root
        self.scratch = None
        self.env = None
        self.python = None

    def paths(self):
        return {"workspace": str(self.workspace), "logs": str(self.logs)}

    def start(self, base):
        self.python = pinned_python()
        self.logs.mkdir(parents=True, mode=0o700)
        clone_pinned(self.source, self.workspace, base)
        stage_template(self.source, self.workspace)
        env = dict(os.environ, ODIN_BUILD_ROOT=str(self.root))
        own = build_dir(self.workspace, env)
        if inside(own, self.source) or inside(own, self.workspace):
            raise Failure(f"build directory {own} is inside a checkout")
        self.scratch = Path(tempfile.mkdtemp(prefix="run.", dir=own))
        self.env = child_env(self.workspace, self.scratch, self.root)

    def close(self):
        if self.scratch:
            shutil.rmtree(self.scratch, ignore_errors=True)


def prepare(jobs, base, record, cancel):
    """Clone and validate every candidate. Returns True when all are prepared."""
    ok = True
    for job in jobs:
        record.set(job.name, state="preparing", **job.paths())
        try:
            job.start(base)
            code = run_child([*job.python, "-c", PREPARE_CODE, job.name], job.workspace,
                             job.env, job.logs / "prepare.out", job.logs / "prepare.err", cancel)
            if code is None:
                record.set(job.name, state="cancelled")
                ok = False
                continue
            raven, bundle = (tagged(job.logs / "prepare.out", t) for t in ("RAVEN", "BUNDLE"))
            if code or not raven or not bundle:
                raise Failure(f"validation exited {code}, see {job.logs / 'prepare.err'}")
            record.set(job.name, state="prepared", raven=raven, bundle=bundle)
            say("prepared", job.name, job.workspace)
        except (Failure, OSError) as error:
            record.set(job.name, state="prepare-failed", note=str(error))
            say("prepare-failed", job.name, error)
            ok = False
    return ok


def check_isolation(jobs, record, source):
    ravens = {os.path.realpath(job_raven(record, j)) for j in jobs}
    if len(ravens) != len(jobs) or any(inside(r, source) or inside(r, j.workspace)
                                       for r in ravens for j in jobs):
        raise Failure("candidates share Raven output with each other or with the source")
    if len({os.path.realpath(j.scratch) for j in jobs}) != len(jobs):
        raise Failure("candidates share scratch")


def job_raven(record, job):
    return record.data["features"][job.name]["raven"]


def live(job, record, cancel):
    if cancel.is_set():
        record.set(job.name, state="cancelled")
        return
    record.set(job.name, state="running")
    say("running", job.name)
    out = job.logs / "run.out"
    try:
        code = run_child([*job.python, "scripts/migration/features.py", "--run", job.name],
                         job.workspace, job.env, out, job.logs / "run.err", cancel)
        run_dir = tagged(out, f"{job.name} entry design-review run") or tagged(out, f"{job.name} entry design run")
        result = tagged(out, "accepted")
        fields = {"exit": code, "run_dir": run_dir}
        if code is None:
            record.set(job.name, state="cancelled", **fields)
        elif code == 0 and result and result.split(" ", 1)[0] == job.name:
            record.set(job.name, state="accepted", result=result.split(" ", 2)[-1], **fields)
        else:
            note = f"exit {code}" if code else "no accepted result in output"
            record.set(job.name, state="failed", note=note, **fields)
    except Exception as error:  # a worker crash must not erase siblings
        record.set(job.name, state="failed", note=f"{type(error).__name__}: {error}")
    say(record.state(job.name), job.name)


def sample_load():
    """Five-minute load average, or None when the platform cannot supply a valid one."""
    try:
        value = float(os.getloadavg()[1])
    except (AttributeError, OSError, IndexError, TypeError, ValueError):
        return None
    return value if math.isfinite(value) and value >= 0 else None


class LoadGate:
    """How many workers may run at once. Without a limit this is the ceiling and never probes."""

    def __init__(self, ceiling, limit=None, sample=None):
        self.ceiling, self.limit = ceiling, limit
        self.sample = sample or sample_load
        self.warned = False

    def allowed(self):
        if self.limit is None:
            return self.ceiling
        try:
            value = float(self.sample())
        except Exception:  # any unusable reading falls back to one worker
            value = None
        if value is None or not math.isfinite(value) or value < 0:
            if not self.warned:
                self.warned = True
                say("warning: load average unavailable or invalid, admitting one worker at a time")
            return 1
        return self.ceiling if value <= self.limit else max(1, self.ceiling - 1)


def run_pool(jobs, workers, record, cancel, load_limit=None, sample=None):
    """Submit in request order only while a slot is free. Load never stops a running worker."""
    gate = LoadGate(workers, load_limit, sample)
    pending, active = list(jobs), set()
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        while active or (pending and not cancel.is_set()):
            try:
                active = {f for f in active if not f.done()}
                while pending and len(active) < workers and not cancel.is_set():
                    if len(active) >= gate.allowed() or cancel.is_set():
                        break
                    active.add(pool.submit(live, pending.pop(0), record, cancel))
                if active:
                    concurrent.futures.wait(active, timeout=POLL_SECONDS,
                                            return_when=concurrent.futures.FIRST_COMPLETED)
            except KeyboardInterrupt:
                cancel.set()


def summary(record, prepare_only):
    done = "prepared" if prepare_only else "accepted"
    rows = record.data["features"]
    say("base", record.data["base"], "record", record.path)
    for name, row in rows.items():
        say(f"{name}: {row.get('state')}")
        for key in ("workspace", "bundle", "run_dir", "result", "logs", "exit", "note"):
            if row.get(key) is not None:
                say(f"  {key}: {row[key]}")
    waiting = [n for n, r in rows.items() if r.get("state") == "accepted"]
    if waiting:
        say("awaiting integration (accepted jobs are not integrated):", ", ".join(waiting))
    return all(r.get("state") == done for r in rows.values())


def execute(names, jobs, prepare_only, source=ROOT, cancel=None, load_limit=None, sample=None):
    """Run the batch. Returns 0 only when every job reached the requested state."""
    source, cancel = Path(source).resolve(), cancel or threading.Event()
    check_names(names, feature_catalog.FEATURES)
    base = snapshot(source)
    own = build_dir(source)
    if inside(own, source):
        raise Failure("build directory is inside the source checkout")
    batch = Path(tempfile.mkdtemp(prefix="parallel.", dir=own))
    record = Record(batch / "batch.json", base)
    record.set(source=str(source), batch=str(batch), mode="prepare-only" if prepare_only else "run",
               jobs=jobs)
    if load_limit is not None:
        record.set(load_limit=load_limit)
    say("batch record", batch / "batch.json")
    root = own.parent
    work = [Job(n, batch, source, root) for n in names]
    for job in work:
        record.set(job.name, state="pending", **job.paths())
    try:
        ok = prepare(work, base, record, cancel)
        if ok:
            check_isolation(work, record, source)
            if git("rev-parse", "--verify", "HEAD^{commit}", cwd=source) != base:
                raise Failure("source HEAD moved after the snapshot")
            if not prepare_only:
                run_pool(work, min(jobs, len(work)), record, cancel, load_limit, sample)
    except Failure as error:
        say("error:", error)
        record.set(error=str(error))
    except KeyboardInterrupt:
        cancel.set()
        record.set(error="interrupted")
    finally:
        for job in work:
            job.close()
        for name in names:
            if cancel.is_set() and record.state(name) in ("pending", "prepared", "running", "preparing"):
                record.set(name, state="cancelled")
    return 0 if summary(record, prepare_only) and "error" not in record.data else 1


def main(argv=None, source=ROOT):
    args = build_parser().parse_args(argv)
    try:
        check_names(args.names, feature_catalog.FEATURES)
        cancel = threading.Event()
        previous = signal.signal(signal.SIGTERM, lambda *_: cancel.set())
        try:
            return execute(args.names, args.jobs or DEFAULT_JOBS, args.prepare_only, source, cancel,
                           args.load_limit)
        finally:
            signal.signal(signal.SIGTERM, previous)
    except (Failure, OSError) as error:
        print(f"parallel.py: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
