"""Run one CLI verification task, or all seven serially with shared root builds.

See docs/migration/noko-cli-build-reuse.md. The selected root binaries are placed
in this invocation before the first script. Scripts copy them from $1. They are
built fresh, except that an owned artifact session may deliver the production
speed build.
"""

import os
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import noko_artifact  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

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
    return subprocess.run(argv, cwd=cwd, env=env).returncode


def exit_status(code):
    return 128 - code if code < 0 else code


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


def prebuild(tasks, root, masters, env, builder, report):
    """Build each selected variant and mode once. Return the first failure status."""
    pairs = dict.fromkeys(
        (variant, mode) for _, _, sequence in tasks for mode, variant, _ in sequence
    )
    for variant, mode in pairs:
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
    masters.chmod(0o500)
    return 0


def run_task(script, root, masters, sealed, env, output, report, launcher):
    """Run one script in its own Raven run. Raven owns that run directory."""
    raven = str(root / ".raven/raven")
    argv = [raven, "builds", "run", "--", "sh", "-e", str(script), str(masters)]
    try:
        status = exit_status(
            launcher(argv, cwd=root, env=env, stdout=output, stderr=output).returncode
        )
    except OSError as error:
        return failure(report, "task-launch", launch_status(error))
    if status == 0 and snapshot(masters) != sealed:
        return failure(report, "master-changed")
    return status


def run_serial(tasks, root, base, builder, report, output, launcher):
    """Build the masters, then run each script. Return the first failure status."""
    masters = base / "m"
    build_temp = base / "tb"
    masters.mkdir(mode=0o700)
    build_temp.mkdir(mode=0o700)
    status = prebuild(tasks, root, masters, scratch_env(root, build_temp), builder, report)
    if status:
        return status
    sealed = snapshot(masters)
    if sealed is None:
        # Two failed reads compare equal, so an unreadable seal cannot prove anything.
        return failure(report, "master-unreadable")
    for number, (name, script, _) in enumerate(tasks, 1):
        temp = base / f"t{number}"
        temp.mkdir(mode=0o700)
        env = scratch_env(root, temp)
        start = time.monotonic()
        status = 1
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
            )
        finally:
            report(
                f"cli-matrix: task {name} status={status} "
                f"seconds={time.monotonic() - start:.1f}"
            )
        if status:
            return status
    return 0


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
    builder=run_build,
    report=None,
    output=None,
    launcher=subprocess.run,
):
    """Run tasks serially with staging in a new private directory. Stop at the first failure."""
    report = report or (lambda line: print(line, flush=True))
    root = Path(os.path.realpath(root))
    base = Path(tempfile.mkdtemp(prefix="cm.", dir=os.path.realpath(run_dir)))
    try:
        status = run_serial(tasks, root, base, builder, report, output, launcher)
    finally:
        # Runs on exceptions too. It never replaces an exception or an earlier status.
        cleanup = release(base / "m", report)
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
