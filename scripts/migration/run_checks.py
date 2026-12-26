#!/usr/bin/env python3
"""Run mise checks with shared builds done once and a machine-wide limit.

`mise run` rebuilds the shared programs for every check, and macOS kills a program
that is overwritten while it runs. So the shared builds run first, then each check
runs with --skip-deps, its own scratch directory and a time limit. Four lock files
limit the checks of all checkouts of this machine together.
"""
import argparse
import datetime
import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import tomllib

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "tests/parallel"), str(ROOT / "scripts")]
import pool  # noqa: E402

SLOTS = 4
# At most four at once is the rule of the handover. Two is the default of the pool.
pool.MAX_WORKERS = SLOTS
SHARED = ("noko:raven", "verify:packages", "build:noko-check")
CHECKS = ("verify:", "test:")


def tasks():
    return tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]


def needs(table, name):
    return [entry.split()[0] for entry in table[name].get("depends", [])]


def is_check(name):
    return name.startswith(CHECKS) and name not in SHARED and name != "test:release"


def complete(table):
    """Every check, also those that `mise run test` does not reach.

    test:itf and test:quint are wrappers that need arguments.
    """
    return sorted(n for n in table if is_check(n) and n not in ("test:itf", "test:quint"))


def closure(table, names):
    """The checks plus every task they need, split into builds and checks."""
    builds, checks = [], []

    def visit(name):
        if name in builds or name in checks:
            return
        for need in needs(table, name):
            visit(need)
        (checks if is_check(name) else builds).append(name)

    for name in names:
        visit(name)
    return builds, checks


def git(*args):
    return subprocess.run(["git", *args], cwd=ROOT, check=True, capture_output=True, text=True).stdout.strip()


def slot_directory():
    path = Path(os.environ.get("NOKO_CHECK_SLOTS", Path.home() / ".builds/noko-slices/slots"))
    path.mkdir(parents=True, exist_ok=True)
    return path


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
    """Order waiting checks by arrival, retaining the four machine-wide locks."""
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
            control.stopping.wait(0.2)
    raise pool.Stopped()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("names", nargs="*", metavar="task")
    parser.add_argument("--all", action="store_true", help="every check of mise.toml")
    parser.add_argument("--jobs", type=int, choices=range(1, SLOTS + 1), default=2)
    parser.add_argument("--timeout", type=int, default=9000, help="seconds for one check")
    parser.add_argument("--report", type=Path, help="write a JSON report")
    args = parser.parse_args()
    table = tasks()
    names = complete(table) if args.all else args.names
    unknown = [n for n in names if n not in table]
    if unknown or not names:
        parser.error(f"unknown tasks {unknown}" if unknown else "name a task or use --all")
    builds, checks = closure(table, names)
    commit, dirty = git("rev-parse", "HEAD"), bool(git("status", "--porcelain"))
    logs = Path(tempfile.mkdtemp(prefix="checks.", dir=os.path.realpath(ROOT / ".raven")))
    results = {}
    report_lock = threading.Lock()
    user_dir = Path.home()
    check_env = os.environ.copy()
    for variable, xdg, default in (
        ("MISE_DATA_DIR", "XDG_DATA_HOME", ".local/share"),
        ("MISE_CACHE_DIR", "XDG_CACHE_HOME", ".cache"),
        ("MISE_STATE_DIR", "XDG_STATE_HOME", ".local/state"),
    ):
        check_env.setdefault(variable, str(Path(os.environ.get(xdg) or user_dir / default) / "mise"))
    check_env.setdefault("ODIN_BUILD_ROOT", str(user_dir / ".builds/odin"))

    def report(finished, status=None):
        data = {"commit": commit, "dirty": dirty, "all": args.all, "finished": finished, "logs": str(logs),
                "time": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
                "failed": sorted(n for n, r in results.items() if r["outcome"] != "passed"),
                "results": dict(sorted(results.items()))}
        if status is not None:
            data["runnerExit"] = status
        if args.report:
            args.report.parent.mkdir(parents=True, exist_ok=True)
            part = args.report.with_name(args.report.name + ".part")
            part.write_text(json.dumps(data, indent=1) + "\n")
            part.replace(args.report)
        return data

    with pool.Control() as control:
        print(f"shared builds: {' '.join(builds)}", flush=True)
        build_log = logs / "builds.log"
        build_started = time.monotonic()
        build_exit = 0
        if builds:
            # One mise call, so that a build shared by several tasks runs once.
            command = ["mise", "run", "--jobs", "1"]
            for index, name in enumerate(builds):
                command += ([":::"] if index else []) + [name]
            with build_log.open("wb") as log:
                done = subprocess.run(command, cwd=ROOT, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
            build_exit = pool.exit_status(done.returncode)
        if build_exit:
            print(f"shared builds failed, see {logs}/builds.log", flush=True)
            for name in checks:
                results[name] = {"outcome": "not run", "log": str(logs / "builds.log"), "seconds": 0}
            results["shared builds"] = {"outcome": "failed", "log": str(build_log), "exit": build_exit,
                                        "seconds": round(time.monotonic() - build_started)}
            report(True, 1)
            return 1
        if "verify:packages" in builds:
            results["verify:packages"] = {"outcome": "passed", "log": str(build_log), "exit": 0,
                                          "seconds": round(time.monotonic() - build_started)}
        if (ROOT / ".raven").is_symlink():
            check_env.setdefault("RAVEN_BUILD_ROOT", str((ROOT / ".raven").resolve().parent))
        quint_tools = user_dir / ".quint"

        def job(name):
            scratch = tempfile.mkdtemp(prefix="run.", dir=odin_paths_root)
            log = logs / (name.replace(":", "-") + ".log")

            def action():
                started, outcome = time.monotonic(), "failed"
                status = None
                slot = take_slot(control)
                started = time.monotonic()
                try:
                    home = Path(scratch) / "home"
                    home.mkdir(mode=0o700)
                    # Reuse installed tools without copying application configuration.
                    for pattern in ("rust-evaluator-v*", "apalache-dist-*"):
                        for installed in quint_tools.glob(pattern):
                            shutil.copytree(installed, home / ".quint" / installed.name)
                    env = dict(check_env, HOME=str(home), XDG_CONFIG_HOME=str(home / ".config"),
                               XDG_DATA_HOME=str(home / ".local/share"), XDG_STATE_HOME=str(home / ".local/state"),
                               XDG_CACHE_HOME=str(home / ".cache"))
                    with open(log, "wb") as out:
                        status = pool.call(["mise", "run", "--skip-deps", name], cwd=str(ROOT), env=env, stdout=out,
                                           stderr=subprocess.STDOUT, timeout=args.timeout)
                    outcome = "passed" if status == 0 else "failed"
                    status = pool.exit_status(status)
                    return status
                except subprocess.TimeoutExpired:
                    outcome = "timed out"
                    status = 124
                    return status
                except pool.Stopped:
                    outcome = "stopped"
                    raise
                finally:
                    slot.close()
                    subprocess.run(["chmod", "-R", "u+rwX", scratch], stderr=subprocess.DEVNULL)
                    shutil.rmtree(scratch, ignore_errors=True)
                    elapsed = round(time.monotonic() - started)
                    with report_lock:
                        results[name] = {"outcome": outcome, "log": str(log), "exit": status, "seconds": elapsed}
                        print(f"{name} {outcome} {elapsed}s", flush=True)
                        report(False)

            inside = tuple(n for n in needs(table, name) if n in checks)
            return pool.Job(name, action, inside, temp=scratch)

        odin_paths_root = subprocess.run([sys.executable, "-B", str(ROOT / "scripts/odin_paths.py")], cwd=ROOT,
                                         check=True, capture_output=True, text=True).stdout.strip()
        outcome = pool.run_jobs([job(n) for n in checks], args.jobs, control, keep_going=True)
    for name in checks:
        results.setdefault(name, {"outcome": "not run", "log": "", "seconds": 0})
    data = report(True, outcome.status)
    print(f"{len(results) - len(data['failed'])} of {len(results)} passed at {commit[:12]}"
          f"{' with local changes' if dirty else ''}")
    for name in data["failed"]:
        print(f"  {results[name]['outcome']}: {name}  {results[name]['log']}")
    return outcome.status


if __name__ == "__main__":
    sys.exit(main())
