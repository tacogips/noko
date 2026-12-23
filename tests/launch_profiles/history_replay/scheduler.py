"""Schedule the random history replay batch on at most two processes.

Design and invariant: docs/migration/noko-history-replay-two-workers.md.
The check imports this module. As a script it is the runner that the test-only
adapter executes: `scheduler.py TRACE...`. It runs under `python -I`, so it
imports only the standard library.
"""
import contextlib
import hashlib
import math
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

BATCH = 1000
FIXTURES = tuple(f"fx{n}" for n in range(1, 10))
WORK_ENV = "HISTORY_SCHEDULE_WORK"
DEADLINE_ENV = "HISTORY_SCHEDULE_DEADLINE"  # absolute time on clock()
RUN_ENV = "HISTORY_SCHEDULE_RUN"  # private run that the check owns and removes
ROOT = Path(__file__).resolve().parents[3]
# Fixture files that workers only read, through links to the pristine tree.
LINKED = ("rid", "grant", "log", "expected")
RUN_NAME = re.compile(r"run\.[A-Za-z0-9]{8}")
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
GRACE = 10.0
# The only stderr a passing worker may write: real refusals of the CLI entry.
REFUSALS = re.compile(rb"(?:noko: workflow (?:status|resume|cancel): [a-z_]+\n)*+")


def clock():
    """Monotonic seconds comparable between processes of one boot."""
    return time.clock_gettime(time.CLOCK_MONOTONIC)


class Survivors(RuntimeError):
    """A process group outlived its shutdown, so its files must stay."""


def run_command(args, env):
    return subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True, text=True, env=env, cwd=ROOT,
                          timeout=60)


def one_line(done):
    """The single line a successful discovery command printed."""
    lines = done.stdout.split("\n")
    if done.returncode != 0 or len(lines) != 2 or not lines[0] or lines[1]:
        raise ValueError(f"{done.args}: exit {done.returncode}, expected one line: {done.stdout!r} {done.stderr!r}")
    return lines[0]


def owned_dir(path):
    """lstat of a real directory of the current user. Links are refused."""
    info = os.lstat(path)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
        raise ValueError(f"not an owned real directory: {path}")
    return info


def user_temp(command=run_command):
    """The physical Darwin user temporary directory, private to this user."""
    raw = one_line(command(["getconf", "DARWIN_USER_TEMP_DIR"], None))
    if not os.path.isabs(raw):
        raise ValueError(f"user temporary directory is not absolute: {raw!r}")
    path = Path(os.path.realpath(raw, strict=True))
    if path == Path(path.anchor) or owned_dir(path).st_mode & 0o077:
        raise ValueError(f"user temporary directory is not private: {path}")
    for parent in path.parents:
        info = os.lstat(parent)
        shared = info.st_mode & 0o022 and not info.st_mode & stat.S_ISVTX
        if not stat.S_ISDIR(info.st_mode) or info.st_uid not in (0, os.getuid()) or shared:
            raise ValueError(f"unsafe ancestor of the user temporary directory: {parent}")
    return path


def checkout_root(base):
    """The directory scripts/odin_paths.py selects for this checkout under base/odin."""
    return base / "odin" / f"{ROOT.name}-{hashlib.sha256(os.fsencode(ROOT)).hexdigest()[:12]}"


def check_run(path, root):
    """A private run directly under root, with no link on the way from the base."""
    path = Path(path)
    if path.parent != root or not RUN_NAME.fullmatch(path.name):
        raise ValueError(f"not a run directory of this checkout: {path}")
    owned_dir(root.parent)
    owned_dir(root)
    if stat.S_IMODE(owned_dir(path).st_mode) != 0o700:
        raise ValueError(f"run directory is not private: {path}")


def allocate_run(command):
    """A new run directory and the root that holds it. Fails closed."""
    base = user_temp(command)
    root = checkout_root(base)
    for directory in (root.parent, root):  # before the helper follows or creates them
        if os.path.lexists(directory):
            owned_dir(directory)
    env = dict(os.environ, ODIN_BUILD_ROOT=str(root.parent))
    found = one_line(command(["python3", "-B", str(ROOT / "scripts/odin_paths.py")], env))
    if found != str(root):
        raise ValueError(f"unexpected build directory: {found!r}")
    owned_dir(root.parent)
    owned_dir(root)
    path = Path(one_line(command(["mktemp", "-d", f"{root}/run.XXXXXXXX"], None)))
    if path.parent != root or not RUN_NAME.fullmatch(path.name):
        raise ValueError(f"unexpected run directory: {path}")
    return path, root


def remove_run(path, identity):
    """Remove exactly the recorded directory, without following links."""
    info = os.lstat(path)
    if not stat.S_ISDIR(info.st_mode) or (info.st_dev, info.st_ino) != identity:
        raise RuntimeError(f"private run was replaced, nothing removed: {path}")
    if not shutil.rmtree.avoids_symlink_attacks:
        raise RuntimeError(f"cannot remove without following links: {path}")
    shutil.rmtree(path)


class PrivateRun:
    def __init__(self, path, received):
        self.path = path
        self._received = received

    def cancelled(self):
        return bool(self._received)


@contextlib.contextmanager
def private_run(command=run_command):
    """Own one private run: allocate it, and remove it on every exit.

    Whoever starts processes inside the block stops and reaps them before
    leaving it. After Survivors the run is retained.
    """
    received = []
    previous = {s: signal.signal(s, lambda signum, _: received.append(signum)) for s in SIGNALS}
    try:
        path, root = allocate_run(command)
        info = owned_dir(path)
        identity = (info.st_dev, info.st_ino)
        keep = False
        try:
            check_run(path, root)
            if not received:
                yield PrivateRun(path, received)
        except Survivors:
            keep = True
            raise
        finally:
            if not keep:
                remove_run(path, identity)
    finally:
        for signum, handler in previous.items():
            signal.signal(signum, handler)
        if received:
            sys.exit(f"FAIL: interrupted by signal {received[0]}")


def choose_workers(load, cpus):
    """Two workers only when at least half of two or more CPUs look idle."""
    if type(cpus) is not int or cpus < 2:
        return 1
    if type(load) not in (int, float) or not math.isfinite(load) or load < 0:
        return 1
    return 2 if load <= cpus / 2 else 1


def measure(getload=os.getloadavg, getcpus=getattr(os, "process_cpu_count", os.cpu_count)):
    """One-minute load and usable CPUs. None means unknown."""
    try:
        load = getload()[0]
    except OSError:
        load = None
    try:
        cpus = getcpus()
    except OSError:
        cpus = None
    return load, cpus


def split(argv, workers):
    """Consecutive slices of argv whose concatenation is argv."""
    if not argv or workers not in (1, 2):
        raise ValueError("a batch needs at least one trace and one or two workers")
    if workers == 1 or len(argv) == 1:
        return [list(argv)]
    k = len(argv) // 2
    return [list(argv[:k]), list(argv[k:])]


def observe_logs(pristine):
    """State of every launch log the fixtures name. Only ENOENT means absent."""
    targets = sorted({(Path(pristine) / name / "log").read_text().strip() for name in FIXTURES})
    states = {}
    for target in targets:
        if not os.path.isabs(target):
            raise ValueError(f"launch log path is not absolute: {target!r}")
        try:
            info = os.lstat(target)
        except FileNotFoundError:
            states[target] = None
            continue
        if not os.path.isfile(target):
            raise ValueError(f"launch log is not a readable file: {target}")
        states[target] = (info.st_dev, info.st_ino, info.st_mode, info.st_size, info.st_mtime_ns,
                          info.st_ctime_ns, Path(target).read_bytes())
    return states


def validate(argv, slices, results):
    """Errors in the finished batch. results holds (slice index, code, stdout, stderr)."""
    errors = []
    if [trace for chunk in slices for trace in chunk] != list(argv) or not all(slices):
        errors.append("slices do not partition the trace argv")
    if sorted(result[0] for result in results) != list(range(len(slices))):
        errors.append("results are missing or duplicated")
        return errors
    for index, code, out, err in sorted(results, key=lambda result: result[0]):
        errors += validate_worker(index, len(slices[index]), code, out, err)
    return errors


def validate_worker(index, count, code, out, err):
    errors = []
    if code != 0:
        errors.append(f"worker {index}: exit status {code}")
    if out != f"Replayed {count} traces (profile-history) leaks=0 bad_frees=0\n".encode():
        errors.append(f"worker {index}: stdout is not the exact report of {count} traces")
    if not REFUSALS.fullmatch(err):
        errors.append(f"worker {index}: unexpected stderr")
    return errors


def stop(children, grace):
    """Terminate, then kill, then reap every child that is still running."""
    for child in children:
        if child.poll() is None:
            child.terminate()
    end = clock() + grace
    for child in children:
        try:
            child.wait(max(0.0, end - clock()))
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()


def copy_fixtures(pristine, root):
    """Fresh writable stores. Everything else stays a link to pristine."""
    root.mkdir(mode=0o700)
    for name in FIXTURES:
        source, fixture = Path(pristine).resolve() / name, root / name
        fixture.mkdir(mode=0o700)
        shutil.copytree(source / "store", fixture / "store", symlinks=True)
        for linked in LINKED:
            (fixture / linked).symlink_to(source / linked)


def run_batch(command, pristine, argv, work, private, workers, deadline, cancelled=lambda: False,
              spawn=subprocess.Popen, grace=GRACE):
    """Run `command + slice` for each slice, each on fresh fixtures copied from pristine.

    Output files go under work. Stores, captures and worker temporary files go
    under private, which the caller owns. Never retries. The returned report has no errors only if every trace of argv
    was replayed by a worker that passed and no launch log changed.
    """
    report = {"errors": [], "results": [], "pids": [], "roots": [], "argv": [], "slices": []}
    errors = report["errors"]
    children = []
    logs = []
    before = None
    dispatch = None
    try:
        slices = report["slices"] = split(argv, workers)
        dispatch = Path(tempfile.mkdtemp(prefix="dispatch-", dir=work))
        report["dispatch"] = dispatch
        base_env = {key: value for key, value in os.environ.items()
                    if key not in (WORK_ENV, DEADLINE_ENV, RUN_ENV, "HISTORY_FIXTURES", "RAVEN_RUNNER")}
        scratch = Path(tempfile.mkdtemp(prefix="batch-", dir=private))
        envs = []
        for index in range(len(slices)):
            (dispatch / f"worker{index}").mkdir(mode=0o700)
            home = scratch / f"worker{index}"
            home.mkdir(mode=0o700)
            root = home / "fixtures"
            copy_fixtures(pristine, root)
            report["roots"].append(root)
            envs.append(dict(base_env, HISTORY_FIXTURES=str(root), TMPDIR=str(home), TMP=str(home), TEMP=str(home)))
        before = observe_logs(pristine)
        for index, chunk in enumerate(slices):
            if cancelled() or clock() >= deadline:
                break
            paths = [dispatch / f"worker{index}" / name for name in ("stdout", "stderr")]
            logs.append(paths)
            args = [*map(str, command), *map(str, chunk)]
            with open(paths[0], "xb") as out, open(paths[1], "xb") as err:
                child = spawn(args, stdin=subprocess.DEVNULL, stdout=out, stderr=err,
                              env=envs[index])
            children.append(child)
            report["pids"].append(child.pid)
            report["argv"].append(args)
        pending = dict(enumerate(children))
        failed = len(children) != len(slices)
        while pending and not failed:
            for index, child in list(pending.items()):
                if child.poll() is None:
                    continue
                del pending[index]
                out, err = (path.read_bytes() for path in logs[index])
                failed = failed or bool(validate_worker(index, len(slices[index]), child.returncode, out, err))
            if cancelled():
                errors.append("cancelled")
                failed = True
            elif pending and clock() >= deadline:
                errors.append("deadline exceeded")
                failed = True
            elif pending and not failed:
                time.sleep(0.02)
    except (OSError, ValueError) as error:
        errors.append(f"batch failed: {error}")
    finally:
        stop(children, grace)
        # Every child is reaped. The logs are compared on failure too.
        if before is not None:
            try:
                if observe_logs(pristine) != before:
                    errors.append("a shared launch log changed during the batch")
            except (OSError, ValueError) as error:
                errors.append(f"cannot observe the launch logs: {error}")
    for index, child in enumerate(children):
        out, err = (path.read_bytes() for path in logs[index])
        report["results"].append((index, child.returncode, out, err))
    errors += validate(argv, report["slices"], report["results"])
    if not errors:
        shutil.rmtree(dispatch)
    return report


def relay(report, out, err):
    """Every worker's bytes unchanged, in slice order, then the batch errors."""
    for _, _, stdout, stderr in report["results"]:
        out.write(stdout)
        err.write(stderr)
        if stderr and not stderr.endswith(b"\n"):
            err.write(b"\n")
    for error in report["errors"]:
        err.write(f"history batch failed: {error}\n".encode())


def group_alive(pgid):
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True  # macOS reports this while only unreaped members remain
    return True


def stop_group(leader, grace):
    """Leave no member of the leader's process group and reap the leader."""
    for signum in (signal.SIGTERM, signal.SIGKILL):
        leader.poll()
        if not group_alive(leader.pid):
            break
        try:
            os.killpg(leader.pid, signum)
        except (ProcessLookupError, PermissionError):
            pass
        end = clock() + grace
        while clock() < end:
            leader.poll()
            if not group_alive(leader.pid):
                break
            time.sleep(0.02)
    leader.wait()
    end = clock() + grace
    while group_alive(leader.pid):
        if clock() >= end:
            raise Survivors(f"process group {leader.pid} survived its shutdown")
        time.sleep(0.02)


def run_group(args, env, cwd, timeout, work, grace=2 * GRACE):
    """Run args as the leader of an owned process group.

    Returns (exit status or None after a timeout, stdout, stderr). The group is
    stopped on every path, including an interruption of this process.
    """
    received = []
    previous = {s: signal.signal(s, lambda signum, _: received.append(signum)) for s in SIGNALS}
    try:
        scratch = Path(tempfile.mkdtemp(prefix="group-", dir=work))
        with open(scratch / "stdout", "xb") as out, open(scratch / "stderr", "xb") as err:
            leader = subprocess.Popen([str(a) for a in args], stdin=subprocess.DEVNULL, stdout=out, stderr=err,
                                      env=env, cwd=cwd, process_group=0)
            code = None
            try:
                end = clock() + timeout
                while code is None and not received and clock() < end:
                    code = leader.poll()
                    if code is None:
                        time.sleep(0.02)
            finally:
                stop_group(leader, grace)
        texts = [(scratch / name).read_text(errors="replace") for name in ("stdout", "stderr")]
    finally:
        for signum, handler in previous.items():
            signal.signal(signum, handler)
    if received:
        sys.exit(f"FAIL: interrupted by signal {received[0]}\n{texts[0]}{texts[1]}")
    return code, texts[0], texts[1]


def main(argv):
    received = []
    for signum in SIGNALS:
        signal.signal(signum, lambda number, _: received.append(number))
    started = clock()
    try:
        work = Path(os.environ[WORK_ENV])
        deadline = float(os.environ[DEADLINE_ENV])
        private = os.environ[RUN_ENV]
    except (KeyError, ValueError):
        sys.exit("history scheduler: the check must supply its work directory, deadline and private run")
    binary, pristine = work / "history-replay", work / "pristine"
    if not (work.is_absolute() and binary.is_file() and pristine.is_dir() and math.isfinite(deadline)):
        sys.exit("history scheduler: invalid work context")
    try:
        check_run(private, checkout_root(user_temp()))
    except (OSError, ValueError) as error:
        sys.exit(f"history scheduler: invalid private run: {error}")
    if (len(argv) != BATCH or len(set(argv)) != BATCH
            or not all(a.endswith(".itf.json") and os.path.isfile(a) for a in argv)):
        sys.exit(f"history scheduler: expected {BATCH} distinct existing ITF traces, got {len(argv)} arguments")
    load, cpus = measure()
    workers = choose_workers(load, cpus)
    report = run_batch([binary], pristine, argv, work, Path(private), workers, deadline, cancelled=lambda: bool(received))
    relay(report, sys.stdout.buffer, sys.stderr.buffer)
    sys.stderr.flush()
    if report["errors"]:
        sys.stdout.flush()
        return 1
    chunks = ",".join(str(len(chunk)) for chunk in report["slices"])
    summary = (f"history batch ok: traces={len(argv)} workers={len(report['slices'])} chunks={chunks} "
               f"load={load} cpus={cpus} seconds={clock() - started:.3f}\n")
    sys.stdout.buffer.write(summary.encode())
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
