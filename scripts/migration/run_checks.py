#!/usr/bin/env python3
"""Run mise checks with shared builds done once and a machine-wide limit.

`mise run` rebuilds the shared programs for every check, and macOS kills a program
that is overwritten while it runs. So the shared builds run first, then each check
runs with --skip-deps, its own scratch directory and a time limit. Two lock files
limit the checks of all checkouts of this machine together.
"""
import argparse
from contextlib import contextmanager
import datetime
import fcntl
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import tomllib

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "tests/parallel"), str(ROOT / "scripts")]
import pool  # noqa: E402
import run_workflow as rw  # noqa: E402

SLOTS = 2
# Include shared builds in the same cross-checkout budget.
pool.MAX_WORKERS = SLOTS
PACKAGES = "verify:packages"
SHARED = ("noko:raven", PACKAGES, "build:noko-check")
CHECKS = ("verify:", "test:")


def tasks():
    return tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]


def needs(table, name):
    return [entry.split()[0] for entry in table[name].get("depends", [])]


def is_check(name):
    return name.startswith(CHECKS) and name not in SHARED and name not in ("test:release", "test:controls")


def complete(table):
    """Every check, also those that `mise run test` does not reach.

    test:itf and test:quint are wrappers that need arguments.
    """
    return sorted(n for n in table if is_check(n) and n not in ("test:itf", "test:quint"))


def closure(table, names, *, build_first=False):
    """The checks plus every task they need, split into builds and checks."""
    builds, checks = [], []
    visiting, visited = set(), set()

    def visit(name):
        if name in visited:
            return
        if name in visiting:
            raise ValueError(f"dependency cycle through {name}")
        if name not in table:
            raise ValueError(f"unknown dependency {name}")
        visiting.add(name)
        for need in needs(table, name):
            if build_first and not is_check(name) and is_check(need):
                raise ValueError(f"build {name} depends on check {need}")
            visit(need)
        visiting.remove(name)
        visited.add(name)
        (checks if is_check(name) else builds).append(name)

    for name in names:
        visit(name)
    return builds, checks


def result_keys(builds, checks):
    return set(checks) | ({PACKAGES} if PACKAGES in builds else set())


def round_graph(table, planned, history):
    """Return current obligations, surviving history and expected result keys."""
    missing = set(planned) - table.keys()
    known = sorted((set(planned) | (set(history) - {"shared builds"})) & table.keys())
    partial = result_keys(*closure(table, known, build_first=True))
    full = result_keys(*closure(table, [*known, *complete(table)], build_first=True))
    return {"known": known, "missing": sorted(missing), "partial": sorted(partial | missing),
            "full": sorted(full)}


def passed(row):
    return (isinstance(row, dict) and row.get("outcome") == "passed"
            and type(row.get("exit")) is int and row["exit"] == 0)


def git(*args):
    return subprocess.run(["git", *args], cwd=ROOT, check=True, capture_output=True, text=True).stdout.strip()


def slot_directory():
    path = Path(os.environ.get("NOKO_CHECK_SLOTS", Path.home() / ".builds/noko-slices/slots"))
    path.mkdir(parents=True, exist_ok=True)
    return path


@contextmanager
def heavy_lock(alone=False):
    """System-kill retries exclude other formal checks and shared builds."""
    with (slot_directory() / "heavy.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX if alone else fcntl.LOCK_SH)
        yield


def earlier_waiter(folder, ticket):
    """A killed waiter loses its lock even when its ticket is left behind."""
    for path in folder.glob("waiting-*"):
        if path.name >= ticket.name:
            continue
        try:
            with path.open("r+") as other:
                fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except FileNotFoundError:
            continue
        except BlockingIOError:
            return True
    return False


def take_slot(control):
    """Order waiting checks by arrival, retaining the two machine-wide locks."""
    folder = slot_directory()
    prefix = f"waiting-{time.monotonic_ns():020d}-"
    with tempfile.NamedTemporaryFile(dir=folder, prefix=prefix) as ticket:
        fcntl.flock(ticket, fcntl.LOCK_EX)
        while not control.stopping.is_set():
            if not earlier_waiter(folder, Path(ticket.name)):
                for number in range(SLOTS):
                    handle = open(folder / f"{number}.lock", "a")
                    try:
                        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        return handle
                    except BlockingIOError:
                        handle.close()
                    except BaseException:
                        handle.close()
                        raise
            control.stopping.wait(0.2)
    raise pool.Stopped()


def wait_for_lock(control, fd):
    while not control.stopping.is_set():
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return
        except BlockingIOError:
            control.stopping.wait(0.2)
    raise pool.Stopped()


@contextmanager
def checkout_owner(control):
    fd = os.open(ROOT, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        wait_for_lock(control, fd)
        yield
    finally:
        os.close(fd)


def take_checkout_lock(control, raven):
    fd = os.open(raven, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        handle = os.open("check-runner.lock", os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK,
                         0o600, dir_fd=fd)
        try:
            info = os.fstat(handle)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise ValueError("check-runner.lock must be a private regular file")
            wait_for_lock(control, handle)
            if not os.path.samestat(os.fstat(fd), raven.lstat()):
                raise ValueError(f"Raven output was replaced: {raven}")
            return os.fdopen(handle, "a")
        except BaseException:
            os.close(handle)
            raise
    finally:
        os.close(fd)


def private_environment(scratch, base):
    home = Path(scratch) / "home"
    home.mkdir(mode=0o700)
    env = dict(base, HOME=str(home), XDG_CONFIG_HOME=str(home / ".config"),
               XDG_DATA_HOME=str(home / ".local/share"), XDG_STATE_HOME=str(home / ".local/state"),
               XDG_CACHE_HOME=str(home / ".cache"), QUINT_HOME=str(home / ".quint"),
               TMPDIR=scratch, TMP=scratch, TEMP=scratch)
    user_home = Path.home()
    cache = base.get("NOKO_RAVEN_CACHE", str(user_home / ".cache/raven"))
    env.setdefault("NOKO_RAVEN_CACHE", cache)
    source = Path(cache) / "apple"
    if not source.is_symlink() and source.is_dir():
        target = home / ".cache/raven/apple"
        try:
            shutil.copytree(source, target, ignore=shutil.ignore_patterns(".new.*"))
        except OSError:
            # An SDK memo can disappear while Raven replaces it.
            shutil.rmtree(target, ignore_errors=True)
    config = Path(base.get("XDG_CONFIG_HOME") or user_home / ".config") / "raven/config.toml"
    config_text = ""
    if config.is_file():
        # Keep the configured Raven output and Veil paths stable across HOME isolation.
        config_text = config.read_text()
        target = home / ".config/raven/config.toml"
        target.parent.mkdir(parents=True)
        target.write_text(config_text.replace("~/", str(user_home) + "/"))
    if "RAVEN_VEIL_HOME" in base:
        override = base["RAVEN_VEIL_HOME"]
        if override.startswith("~/"):
            env["RAVEN_VEIL_HOME"] = str(user_home / override[2:])
    else:
        try:
            veil = tomllib.loads(config_text).get("veil", {})
        except tomllib.TOMLDecodeError:
            return env  # Raven reports invalid settings when a command uses them.
        if isinstance(veil, dict) and "home" not in veil:
            env["RAVEN_VEIL_HOME"] = str(user_home / ".cache/raven/veil")
    return env


def write_report(path, data):
    parent = path.parent
    parent.mkdir(parents=True, exist_ok=True)
    if path.is_symlink() or (path.exists() and (
            not stat.S_ISREG(path.lstat().st_mode) or path.lstat().st_nlink != 1)):
        raise ValueError(f"unsafe report path: {path}")
    with tempfile.NamedTemporaryFile(mode="w", dir=parent, prefix=".report-", delete=False) as out:
        pending = Path(out.name)
        try:
            json.dump(data, out, indent=1)
            out.write("\n")
            out.close()
            pending.replace(path)
        finally:
            pending.unlink(missing_ok=True)


def startup_failure(args, status, cause, *, commit=None, dirty=False):
    print(cause, file=sys.stderr)
    if args.report:
        path = args.report.absolute()
        # No early failure report may follow a link into a refused output.
        refused = [ROOT / name for name in (".raven", "_apalache-out")]
        refused.extend(slot.resolve() for slot in tuple(refused) if slot.is_symlink())
        if not any(path.is_relative_to(slot) for slot in refused) and path.resolve() == path:
            data = {"commit": commit, "dirty": dirty, "all": args.all, "finished": False,
                    "logs": "", "failed": [], "results": {}, "runnerExit": status, "error": str(cause)}
            try:
                write_report(path, data)
            except (OSError, ValueError) as error:
                print(f"cannot publish the startup report: {error}", file=sys.stderr)
    return status


def not_run(log=""):
    return {"outcome": "not run", "log": str(log), "seconds": 0}


def return_status(control):
    return 128 + control.received[0] if control.received else 1


def main():
    started = time.monotonic()
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("names", nargs="*", metavar="task")
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument("--all", action="store_true", help="every check of mise.toml")
    selection.add_argument("--integration", metavar="HEAD", help="run known checks before the rest of the suite")
    parser.add_argument("--missing", action="append", default=[], metavar="TASK",
                        help="a required task absent from the integration revision")
    parser.add_argument("--jobs", type=int, choices=range(1, SLOTS + 1), default=2)
    parser.add_argument("--timeout", type=int, default=9000, help="seconds for one check")
    parser.add_argument("--report", type=Path, help="write a JSON report")
    args = parser.parse_args()
    if args.missing and args.integration is None:
        parser.error("--missing requires --integration")
    lock_started = time.monotonic()
    with pool.Control() as control:
        commit, dirty = None, False
        try:
            with checkout_owner(control):
                setup = rw.raven_setup(ROOT)
                raven = ROOT / ".raven"
                if setup is not None:
                    commit, dirty = git("rev-parse", "HEAD"), bool(git("status", "--porcelain"))
                    if args.integration is not None and (commit != args.integration or dirty):
                        raise ValueError("integration did not start on the expected clean revision")
                    with take_slot(control), heavy_lock():
                        exe = setup["bootstrap"](ROOT)
                    raven = setup["placement"](exe, ROOT, prepare=True, local=True)
                    if git("rev-parse", "HEAD") != commit or (not dirty and git("status", "--porcelain")):
                        raise ValueError("checkout revision or cleanliness changed during Raven preparation")
                elif raven.resolve() != raven:
                    raise ValueError(f"cannot use unvalidated Raven output at {raven}")
                with take_checkout_lock(control, raven):
                    return run(args, parser, control, raven, started, time.monotonic() - lock_started,
                               native=setup is not None)
        except pool.Stopped:
            return return_status(control)
        except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
            return startup_failure(args, 1, error, commit=commit, dirty=dirty)


def run(args, parser, control, raven, started, checkout_wait, *, native=False):
    integration = args.integration is not None
    results, build_seconds = {}, {}
    build_results = {}
    build_wait = {}
    report_lock = threading.Lock()
    full = args.all
    snapshot = None
    dirty = False
    invalid = False

    def stable():
        nonlocal dirty, invalid
        try:
            observed = git("rev-parse", "HEAD")
            dirty |= bool(git("status", "--porcelain"))
            invalid |= observed != commit or dirty
        except (OSError, subprocess.SubprocessError) as error:
            print(f"cannot validate integration revision: {error}", file=sys.stderr)
            invalid = True
        return not invalid and not control.stopping.is_set()

    def report(finished, status=None, *, publish=True):
        data = {"commit": commit, "dirty": dirty, "all": full, "finished": finished, "logs": str(logs),
                "time": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
                "failed": sorted(n for n, r in results.items() if r["outcome"] != "passed"),
                "results": dict(sorted(results.items())), "checkoutWaitSeconds": checkout_wait,
                "wallSeconds": time.monotonic() - started, "buildSeconds": dict(build_seconds), "buildQueueSeconds": dict(build_wait),
                "buildResults": dict(build_results)}
        if status is not None:
            data["runnerExit"] = status
        if snapshot is not None:
            data["known"] = snapshot
        if args.report and publish:
            write_report(args.report, data)
        return data

    def finish(status, *, unfinished=False):
        if integration and (not stable() or unfinished):
            status = status or return_status(control)
            report(False, status)
            print("integration did not finish on the expected clean revision", file=sys.stderr)
            return status
        data = report(True, status)
        print(f"{len(results) - len(data['failed'])} of {len(results)} passed at {commit[:12]}"
              f"{' with local changes' if dirty else ''}")
        for name in data["failed"]:
            print(f"  {results[name]['outcome']}: {name}  {results[name]['log']}")
        return status

    if integration:
        commit = args.integration
        logs = Path(tempfile.mkdtemp(prefix="checks.", dir=raven))
        results.update((name, not_run()) for name in args.missing)
        report(False)
        if not stable():
            return finish(1)

    table = tasks()
    names = complete(table) if args.all else args.names
    unknown = [n for n in names if n not in table]
    if unknown or (not integration and not names):
        parser.error(f"unknown tasks {unknown}" if unknown else "name a task or use --all")
    if integration and set(args.missing) & table.keys():
        parser.error("--missing named a task present in the table")
    try:
        builds, checks = closure(table, names, build_first=integration)
        if integration:
            all_builds, all_checks = closure(table, [*names, *complete(table)], build_first=True)
            known_builds, known_checks = set(builds), set(checks)
            delta_builds = [name for name in all_builds if name not in known_builds]
            delta_checks = [name for name in all_checks if name not in known_checks]
    except ValueError as error:
        parser.error(str(error))

    if not integration:
        commit, dirty = git("rev-parse", "HEAD"), bool(git("status", "--porcelain"))
        logs = Path(tempfile.mkdtemp(prefix="checks.", dir=raven))

    user_dir = Path.home()
    check_env = os.environ.copy()
    # Resolve before private HOME changes, so all slices share the same cache.
    check_env["NOKO_CHECK_SLOTS"] = str(slot_directory().resolve())
    check_env.setdefault("NOKO_FORMAL_CACHE", str(slot_directory().resolve() / "evidence"))
    check_env["NOKO_CHECK_IN_SLOT"] = "1"
    check_env["MISE_JOBS"] = "1"
    check_env["LEAN_NUM_THREADS"] = "1"
    for variable, xdg, default in (
        ("MISE_DATA_DIR", "XDG_DATA_HOME", ".local/share"),
        ("MISE_CACHE_DIR", "XDG_CACHE_HOME", ".cache"),
        ("MISE_STATE_DIR", "XDG_STATE_HOME", ".local/state"),
    ):
        check_env.setdefault(variable, str(Path(os.environ.get(xdg) or user_dir / default) / "mise"))
    check_env.setdefault("ODIN_BUILD_ROOT", str(user_dir / ".builds/odin"))
    if (ROOT / ".raven").is_symlink() and not (
            Path(os.environ.get("XDG_CONFIG_HOME") or user_dir / ".config") / "raven/config.toml").is_file():
        check_env.setdefault("RAVEN_BUILD_ROOT", str(raven.parent))
    quint_tools = Path(check_env.get("QUINT_HOME") or user_dir / ".quint").expanduser()

    def resolve_odin_root():
        return subprocess.run([sys.executable, "-B", str(ROOT / "scripts/odin_paths.py")], cwd=ROOT,
                              check=True, capture_output=True, text=True).stdout.strip()

    def build_phase(builds, checks, delta):
        if not builds:
            return 0
        print(f"shared builds: {' '.join(builds)}", flush=True)
        base_command = ["mise", "run", "--jobs", "1"]
        if delta:
            batches = [(f"delta-build-{index}.log", [name]) for index, name in enumerate(builds, 1)]
            base_command.append("--skip-deps")
        else:
            batches = [("builds.log", builds)]
        for filename, batch in batches:
            if control.stopping.is_set():
                raise pool.Stopped()
            log = logs / filename
            command = base_command.copy()
            for index, name in enumerate(batch):
                command += ([":::"] if index else []) + [name]
            queued = time.monotonic()
            with take_slot(control), heavy_lock(), log.open("wb") as out:
                build_started = time.monotonic()
                build_wait[filename] = build_started - queued
                if native:
                    with tempfile.TemporaryDirectory(prefix="run.", dir=resolve_odin_root()) as scratch:
                        try:
                            done = subprocess.run(command, cwd=ROOT, env=private_environment(scratch, check_env),
                                                  stdin=subprocess.DEVNULL, stdout=out, stderr=out,
                                                  timeout=args.timeout)
                            status = done.returncode
                        except subprocess.TimeoutExpired:
                            status = 124
                else:
                    status = subprocess.run(command, cwd=ROOT, stdin=subprocess.DEVNULL,
                                            stdout=out, stderr=out).returncode
            status = pool.exit_status(status)
            duration = build_seconds[filename] = time.monotonic() - build_started
            row = {"outcome": "failed" if status else "passed", "log": str(log),
                   "exit": status, "seconds": round(duration)}
            build_results[filename] = row
            if PACKAGES in batch and (not status or delta):
                results[PACKAGES] = row
            if status:
                print(f"shared builds failed, see {log}", flush=True)
                results["shared builds"] = row
                results.update((name, not_run(log)) for name in checks)
                if integration and PACKAGES in builds:
                    results.setdefault(PACKAGES, not_run(log))
                return 1
        return 0

    def check_phase(checks):
        if not checks:
            return 0
        odin_root = resolve_odin_root()
        phase_names = set(checks)
        # Stable priority within the dependency graph. Slow searches start last.
        checks = sorted(checks, key=lambda name: any(word in name for word in
                        ("veil", "quint", "lean", "cli-matrix", "step-combinations", "prompt-stress")))

        def job(name):
            predecessors = tuple(n for n in needs(table, name) if n in phase_names)
            log = logs / (name.replace(":", "-") + ".log")

            def action():
                if integration:
                    with report_lock:
                        if not all(passed(results.get(n)) for n in predecessors):
                            results[name] = not_run()
                            return 1
                scratch = tempfile.mkdtemp(prefix="run.", dir=odin_root)
                outcome, status, slot = "failed", None, None
                queue_started = time.monotonic()
                queue_seconds, execution_seconds = None, None
                try:
                    slot = take_slot(control)
                    queue_seconds = time.monotonic() - queue_started
                    env = private_environment(scratch, check_env)
                    home = Path(env["HOME"])
                    # Reuse installed tools without copying application configuration.
                    patterns = ["rust-evaluator-v*"]
                    if "java" in table[name].get("tools", {}):
                        patterns.append("apalache-dist-*")
                    for pattern in patterns:
                        for installed in quint_tools.glob(pattern):
                            shutil.copytree(installed, home / ".quint" / installed.name)
                    with log.open("wb") as out:
                        execution_started = time.monotonic()
                        try:
                            status = pool.call(["mise", "run", "--skip-deps", name], cwd=str(ROOT), env=env,
                                               stdout=out, stderr=subprocess.STDOUT, timeout=args.timeout,
                                               tokens=(scratch,))
                        finally:
                            execution_seconds = time.monotonic() - execution_started
                    outcome = "passed" if status == 0 else "failed"
                    status = pool.exit_status(status)
                    return status
                except subprocess.TimeoutExpired:
                    outcome, status = "timed out", 124
                    return status
                except pool.Stopped:
                    outcome = "stopped"
                    raise
                finally:
                    if slot is not None:
                        slot.close()
                    subprocess.run(["chmod", "-R", "u+rwX", scratch], stderr=subprocess.DEVNULL)
                    shutil.rmtree(scratch, ignore_errors=True)
                    elapsed = round(time.monotonic() - queue_started - (queue_seconds or 0))
                    with report_lock:
                        results[name] = {"outcome": outcome, "log": str(log), "exit": status, "seconds": elapsed,
                                         "queueSeconds": queue_seconds, "executionSeconds": execution_seconds}
                        print(f"{name} {outcome} {elapsed}s", flush=True)
                        report(False)

            return pool.Job(name, action, predecessors)

        outcome = pool.run_jobs([job(name) for name in checks], args.jobs, control, keep_going=True)
        if integration and (control.stopping.is_set() or pool.STOPPED in outcome.outcomes.values()):
            raise pool.Stopped()
        if integration and any(name not in results and outcome.outcomes.get(name) != pool.NOT_RUN for name in checks):
            raise RuntimeError("check pool returned without recording an executed result")
        for name in checks:
            results.setdefault(name, not_run())
        if integration:
            failed = any(not passed(results[name]) for name in checks)
            if bool(outcome.status) != failed:
                raise RuntimeError("check pool status disagrees with recorded results")
        return outcome.status

    def phase(builds, checks, *, delta=False):
        if integration and not stable():
            raise pool.Stopped()
        status = build_phase(builds, checks, delta)
        if integration and not stable():
            raise pool.Stopped()
        if not status:
            status = check_phase(checks)
        if integration and not stable():
            raise pool.Stopped()
        if integration and not status and not all(passed(results.get(n)) for n in result_keys(builds, checks)):
            raise RuntimeError("phase returned success without passing every expected result")
        return status

    try:
        status = phase(builds, checks)
        if not integration:
            return finish(status)
        status = status or int(bool(args.missing))
        if status:
            return finish(status)
        snapshot = report(True, 0, publish=False)
        full = True
        report(False)
        return finish(phase(delta_builds, delta_checks, delta=True))
    except pool.Stopped:
        return finish(return_status(control), unfinished=True)
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        if not integration:
            raise
        print(f"integration phase failed: {error}", file=sys.stderr)
        return finish(1, unfinished=True)


if __name__ == "__main__":
    sys.exit(main())
