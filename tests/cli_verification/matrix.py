"""Run one CLI verification task, or all seven with shared root builds.

See docs/migration/noko-cli-build-reuse.md. The selected root binaries are placed
in this invocation before the first script. Scripts copy them from $1. They are
built fresh, except that an owned artifact session may deliver the production
speed build. Builds and then scripts run at most NOKO_CHECK_WORKERS at a time,
see docs/migration/noko-parallel-checks.md.
"""

import os
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests/parallel"))
import noko_artifact  # noqa: E402
import check_modes  # noqa: E402
import pool  # noqa: E402

SCRIPTS = Path("tests/cli_verification")
MODES = check_modes.select(("none", "speed"))
SOURCE_PACKAGE = "odin/cmd/noko"
# The only build that an owned artifact session may deliver.
SESSION_VARIANT = "production"
SESSION_MODE = "speed"


def tasks_for(modes):
    """The copy plan of every task for the given compile modes."""

    def requests(*outputs):
        return tuple(
            (mode, variant, out.format(mode=mode)) for mode in modes for variant, out in outputs
        )

    def pair(production, driver):
        return requests(("production", production), ("driver", driver))

    return (
        ("test:model-switch", "model_switch.sh", pair("noko-{mode}", "noko-driver-{mode}")),
        ("test:launch-profiles", "launch_profiles.sh", pair("noko-{mode}", "noko-driver-{mode}")),
        ("verify:run-wait", "run_wait.sh", pair("noko-wait-{mode}", "noko-wait-driver-{mode}")),
        ("verify:durable-routes", "durable_routes.sh", requests(("production", "{mode}/noko"))),
        ("verify:durable-plan", "durable_plan.sh", pair("noko-{mode}", "noko-driver-{mode}")),
        ("verify:run-progress", "run_progress.sh", pair("rp-noko-{mode}", "rp-driver-{mode}")),
        (
            "verify:plan-questions",
            "plan_questions.sh",
            pair("noko-question-{mode}", "noko-question-driver-{mode}"),
        ),
    )


TASKS = tasks_for(MODES)


def select_tasks(name):
    if name == "matrix":
        return TASKS
    chosen = tuple(task for task in TASKS if task[0] == name)
    if len(chosen) != 1:
        raise SystemExit("cli-matrix: unknown task")
    return chosen


def command(variant, mode, out):
    define = {"production": [], "driver": ["-define:RUNHOST_DRIVER=true"]}[variant]
    return ["odin", "build", SOURCE_PACKAGE, "-vet", f"-o:{mode}", *define, f"-out:{out}"]


def build_command(variant, mode, out, env):
    """The direct build, or the session helper for the exact plain production speed recipe."""
    argv = command(variant, mode, out)
    plain = ["odin", "build", SOURCE_PACKAGE, "-vet", f"-o:{SESSION_MODE}", f"-out:{out}"]
    reusable = (
        variant == SESSION_VARIANT
        and mode == SESSION_MODE
        and bool(env.get(noko_artifact.STATE_VARIABLE))
        and argv == plain
    )
    return noko_artifact.command(argv) if reusable else argv


def run_build(argv, cwd, env):
    return pool.call(argv, cwd=cwd, env=env)


def launch_task(argv, cwd, env, stdout, stderr):
    """Run one Raven launch. Its private temporary directory identifies its processes."""
    code = pool.call(argv, cwd=cwd, env=env, stdout=stdout, stderr=stderr, tokens=(env["TMPDIR"],))
    return subprocess.CompletedProcess(argv, code)


exit_status = pool.exit_status


def launch_status(error):
    return 127 if isinstance(error, FileNotFoundError) else 126


def failure(report, label, status=1):
    report(f"cli-matrix: failure {label} status={status}")
    return status


def scratch_env(root, temp):
    env = dict(os.environ, PWD=str(root))
    env.pop("RAVEN_RUN_DIR", None)
    env.update(TMPDIR=str(temp), TMP=str(temp), TEMP=str(temp))
    return env


def usable(product):
    """A nonempty, executable, singly linked regular file."""
    try:
        info = os.lstat(product)
    except OSError:
        return False
    return (
        stat.S_ISREG(info.st_mode)
        and info.st_nlink == 1
        and info.st_size > 0
        and bool(info.st_mode & stat.S_IXUSR)
    )


def snapshot(masters):
    """Stat facts that change on accidental writes, replacement, linking or chmod."""
    try:
        facts = {}
        for path in (masters, *sorted(masters.iterdir())):
            info = os.lstat(path)
            facts[path.name] = (
                info.st_dev,
                info.st_ino,
                info.st_mode,
                info.st_nlink,
                info.st_size,
                info.st_mtime_ns,
                info.st_ctime_ns,
            )
        return facts
    except OSError:
        return None


def build_one(variant, mode, root, masters, env, builder, report):
    """Build one variant and mode. Return its failure status."""
    master = masters / f"{variant}-{mode}"
    if os.path.lexists(master):
        return failure(report, "foreign-product")
    start = time.monotonic()
    label, status = "build", 1
    try:
        status = exit_status(builder(build_command(variant, mode, master, env), root, env))
    except OSError as error:
        label, status = "build-launch", launch_status(error)
    finally:
        report(
            f"cli-matrix: build {variant} -o:{mode} status={status} "
            f"seconds={time.monotonic() - start:.1f}"
        )
    if status:
        return failure(report, label, status)
    if not usable(master):
        return failure(report, "product")
    master.chmod(0o555)
    return 0


def build_jobs(tasks, root, masters, env, builder, report):
    """One job per selected variant and mode, in first-use order."""
    pairs = dict.fromkeys(
        (variant, mode) for _, _, sequence in tasks for mode, variant, _ in sequence
    )
    return [
        pool.Job(
            f"build {variant} -o:{mode}",
            lambda variant=variant, mode=mode: build_one(
                variant, mode, root, masters, env, builder, report
            ),
        )
        for variant, mode in pairs
    ]


def run_task(script, root, masters, sealed, env, output, report, launcher, after=None):
    """Run one script in its own Raven run. Raven owns that run directory."""
    raven = str(root / ".raven/raven")
    argv = [raven, "builds", "run", "--", "sh", "-e", str(script), str(masters)]
    try:
        status = exit_status(
            launcher(argv, cwd=root, env=env, stdout=output, stderr=output).returncode
        )
    except OSError as error:
        return failure(report, "task-launch", launch_status(error))
    if snapshot(masters) != sealed:
        if status == 0:
            return failure(report, "master-changed")
        if after:
            after()
    return status


def task_job(number, task, root, base, masters, sealed, output, report, launcher, running, journal):
    name, script, _ = task

    def action():
        temp = base / f"t{number}"
        temp.mkdir(mode=0o700)
        env = scratch_env(root, temp)
        start = time.monotonic()
        status = 1

        def changed():
            if journal:
                others = ", ".join(sorted(running - {name})) or "none"
                journal(f"masters changed after {name}, also running: {others}")

        running.add(name)
        try:
            status = run_task(
                root / SCRIPTS / script,
                root,
                masters,
                sealed,
                env,
                output,
                report,
                launcher,
                changed,
            )
        finally:
            running.discard(name)
            report(
                f"cli-matrix: task {name} status={status} "
                f"seconds={time.monotonic() - start:.1f}"
            )
        return status

    return pool.Job(name, action)


def run_pool(tasks, root, base, builder, report, output, launcher, workers, journal, control):
    """Build the masters, then run the scripts. Return the first failure status."""
    masters = base / "m"
    build_temp = base / "tb"
    masters.mkdir(mode=0o700)
    build_temp.mkdir(mode=0o700)
    logs = None
    if journal:
        logs = base / "log"
        logs.mkdir(mode=0o700)

    def run(jobs, folder):
        if logs is None:
            return pool.run_jobs(jobs, workers, control)
        (logs / folder).mkdir(mode=0o700)
        return pool.run_jobs(jobs, workers, control, logs=logs / folder, emit=journal)

    def not_run():
        if journal:
            for name, _, _ in tasks:
                journal(f"result {name} {pool.NOT_RUN}")

    builds = build_jobs(tasks, root, masters, scratch_env(root, build_temp), builder, report)
    status = run(builds, "build").status
    if status:
        not_run()
        return status
    masters.chmod(0o500)
    sealed = snapshot(masters)
    if sealed is None:
        # Two failed reads compare equal, so an unreadable seal cannot prove anything.
        not_run()
        return failure(report, "master-unreadable")
    running = set()
    jobs = [
        task_job(number, task, root, base, masters, sealed, output, report, launcher, running, journal)
        for number, task in enumerate(tasks, 1)
    ]
    unchanged = True
    try:
        status = run(jobs, "task").status
    finally:
        # On every path, after the last task has ended.
        unchanged = snapshot(masters) == sealed
        if journal:
            journal("masters unchanged" if unchanged else "masters changed")
    if not status and not unchanged:
        return failure(report, "master-changed")
    return status


def release(masters, report):
    """Make the masters removable again. Report a failure without its private path."""
    try:
        if masters.is_dir() and not masters.is_symlink():
            masters.chmod(0o700)
    except OSError:
        return failure(report, "cleanup")
    return 0


def execute(
    tasks,
    root,
    run_dir,
    builder=None,
    report=None,
    output=None,
    launcher=None,
    workers=None,
    journal=None,
):
    """Run tasks with staging in a new private directory. Stop at the first failure.

    A caller that supplies the builder or launcher gets one worker and no journal.
    """
    own = builder is None and launcher is None
    closed = threading.Event()

    def emit(line):
        pool.line(line)

    report = report or emit
    if own:
        if workers is None:
            workers = pool.worker_count()
        if journal is None:
            journal = lambda line: report(f"cli-matrix: {line}")
    workers = workers or 1
    builder = builder or run_build
    launcher = launcher or launch_task
    root = Path(os.path.realpath(root))
    base = Path(tempfile.mkdtemp(prefix="cm.", dir=os.path.realpath(run_dir)))
    with pool.Control() as control:
        direct = report

        def safe_report(line):
            # A closed output must not turn a stop into a failure.
            try:
                direct(line)
            except OSError:
                if not control.stopping.is_set():
                    raise
                closed.set()
                pool.discard_output()

        try:
            status = run_pool(
                tasks, root, base, builder, safe_report, output, launcher, workers, journal, control
            )
        finally:
            # Runs on exceptions too. It never replaces an exception or an earlier status.
            cleanup = release(base / "m", safe_report)
    return status or cleanup


def main(argv):
    if len(argv) != 1:
        raise SystemExit("usage: matrix.py TASK|matrix")
    tasks = select_tasks(argv[0])
    run_dir = os.environ.get("RAVEN_RUN_DIR", "")
    if not os.path.isabs(run_dir) or not os.path.isdir(run_dir):
        raise SystemExit("cli-matrix: run through raven builds run")
    if Path.cwd().resolve() != ROOT:
        raise SystemExit("cli-matrix: run from the checkout root")
    return execute(tasks, ROOT, run_dir)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
