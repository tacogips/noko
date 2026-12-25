"""Wiring, copy plan and failure checks for matrix.py. Needs no compiler or Git history.

Synthetic scripts and builds here establish control behavior only. The real
checks are evidence only when verify:cli-matrix runs them.
"""

import contextlib
import importlib.util
import json
import os
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest import mock

import matrix
import noko_artifact as artifact  # matrix puts scripts/ on the import path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
# The tests below describe the release plan, whatever ODIN_CHECK_RELEASE says here.
BOTH = ("none", "speed")
matrix.TASKS = matrix.tasks_for(BOTH)
NAMES = [name for name, _, _ in matrix.TASKS]
FULL = ["noko:raven", "verify:packages", "build:hako-sqlite"]
SHELL = ".raven/raven builds run -- sh -e -c"
LEGACY = (
    '(cd "$legacy_src" && odin build odin/cmd/noko -vet -o:"$mode" '
    '-out:"$work/noko-legacy-$mode")'
)
INDIVIDUAL_TASKS = {
    "test:model-switch": "verify:cli-matrix",
    "test:launch-profiles": "verify:cli-matrix",
    "verify:run-progress": "verify:cli-matrix",
    "verify:durable-window": "verify:windows",
}
STANDALONE_WINDOWS = ("verify:durable-window", "verify:fanout-window")
REUSED = ("production", "speed")
SESSION_VARIABLES = (artifact.STATE_VARIABLE, artifact.CAPABILITY_VARIABLE)
HELPER = [sys.executable, "-IB", str(Path(artifact.__file__).resolve()), "build", "--"]

FAKE_COMPILER = """#!{python}
import os, signal, sys
from pathlib import Path
here = Path(__file__).resolve().parent
with open(here / "calls", "a") as log:
    log.write(sys.argv[1] + "\\n")
if (here / "signal").exists():
    os.kill(os.getpid(), signal.SIGTERM)
if (here / "fail").exists():
    sys.exit(7)
if sys.argv[1] == "build":
    out = Path(sys.argv[-1].removeprefix("-out:"))
    stamp = (here / "stamp").read_text()
    out.write_text(" ".join(["odin", *sys.argv[1:-1]]) + "\\n" + stamp + "\\n")
    out.chmod(0o755)
"""

# The real helper over a fixture checkout. Its CLI always uses the real checkout.
SESSION_HELPER = """import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import noko_artifact as artifact
root, tools = Path(sys.argv[2]), Path(sys.argv[3])

def toolchain(config, environ):
    if (tools / "unproven").exists():
        raise artifact.Fallback("unproven-toolchain")
    return "toolchain"

config = artifact.Config(
    root=root, compiler=str(tools / "odin"), gitlinks=lambda root: "pins", toolchain=toolchain
)
sys.exit(artifact.build(sys.argv[4:], config))
"""


def expected_flags(variant, mode):
    flags = ["odin", "build", "odin/cmd/noko", "-vet", "-o:" + mode]
    if variant == "driver":
        flags.append("-define:RUNHOST_DRIVER=true")
    return flags


def pairs(tasks):
    """The distinct root builds of a selection, in first-use order."""
    return list(
        dict.fromkeys(
            (variant, mode) for _, _, sequence in tasks for mode, variant, _ in sequence
        )
    )


def copy_lines(text):
    return [line.strip() for line in text.splitlines() if line.strip().startswith("cp ")]


def copied(text):
    """The (mode, variant, destination) deliveries that the cp lines of a script name."""
    found = []
    for mode in ("none", "speed"):
        for line in copy_lines(text):
            _, source, target = shlex.split(line.replace("$mode", mode))
            if not source.startswith("$1/") or not target.startswith("$work/"):
                found.append((source, target))
                continue
            variant, _, built = source.removeprefix("$1/").partition("-")
            found.append((built, variant, target.removeprefix("$work/")))
    return found


def root_builds(text):
    return [line.strip() for line in text.splitlines() if "odin build odin/cmd/noko " in line]


def closure(tasks, names):
    """Every task that the depends lists reach from names, names included."""
    found, pending = set(), list(names)
    while pending:
        name = pending.pop()
        if name not in found:
            found.add(name)
            pending.extend(tasks.get(name, {}).get("depends", []))
    return found


def window_plan():
    spec = importlib.util.spec_from_file_location(
        "window_plan", ROOT / "tests/window_verification/plan.py"
    )
    module = importlib.util.module_from_spec(spec)
    # Its dataclass looks the module up by name while it loads.
    with mock.patch.dict(sys.modules, {spec.name: module}):
        spec.loader.exec_module(module)
    return module


class Plan(unittest.TestCase):
    def test_default_plan_is_unoptimized_only(self):
        wanted = (
            ("test:model-switch", (("none", "production", "noko-none"), ("none", "driver", "noko-driver-none"))),
            ("test:launch-profiles", (("none", "production", "noko-none"), ("none", "driver", "noko-driver-none"))),
            ("verify:run-wait", (("none", "production", "noko-wait-none"), ("none", "driver", "noko-wait-driver-none"))),
            ("verify:durable-routes", (("none", "production", "none/noko"),)),
            ("verify:durable-plan", (("none", "production", "noko-none"), ("none", "driver", "noko-driver-none"))),
            ("verify:run-progress", (("none", "production", "rp-noko-none"), ("none", "driver", "rp-driver-none"))),
            ("verify:plan-questions",
             (("none", "production", "noko-question-none"), ("none", "driver", "noko-question-driver-none"))),
        )
        self.assertEqual(tuple((name, plan) for name, _, plan in matrix.tasks_for(("none",))), wanted)

    def test_task_wiring(self):
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        entry = "set -eu\npython -B tests/cli_verification/matrix.py {}\n"
        for name in NAMES:
            depends = FULL[:2] if name == "test:launch-profiles" else FULL
            self.assertEqual(tasks[name]["depends"], depends, name)
            self.assertEqual(tasks[name]["shell"], SHELL, name)
            self.assertEqual(tasks[name]["run"], entry.format(name), name)
        group = tasks["verify:cli-matrix"]
        self.assertEqual(group["depends"], FULL)
        self.assertEqual(group["shell"], SHELL)
        self.assertEqual(
            group["run"],
            "set -eu\npython -B tests/cli_verification/check.py\n"
            "python -B tests/cli_verification/matrix.py matrix\n",
        )
        callers = {
            name
            for name, task in tasks.items()
            if "cli_verification/matrix.py" in str(task.get("run", ""))
        }
        self.assertEqual(callers, {*NAMES, "verify:cli-matrix"})
        aggregate = tasks["test"]["depends"]
        self.assertEqual(aggregate.count("verify:cli-matrix"), 1)
        self.assertFalse(set(NAMES) & set(aggregate))

    def test_aggregates_cover_the_individual_tasks(self):
        """test needs no standalone call because its aggregates run the same work."""
        tasks = tomllib.loads((ROOT / "mise.toml").read_text())["tasks"]
        aggregate = tasks["test"]["depends"]
        reached = closure(tasks, aggregate)
        for standalone in (*NAMES, *STANDALONE_WINDOWS):
            self.assertNotIn(standalone, reached)
        for name, group in INDIVIDUAL_TASKS.items():
            self.assertEqual(aggregate.count(group), 1, group)
            self.assertLessEqual(set(tasks[name]["depends"]), set(tasks[group]["depends"]), name)

        group_lines = tasks["verify:cli-matrix"]["run"].splitlines()
        self.assertIn("python -B tests/cli_verification/matrix.py matrix", group_lines)
        grouped = matrix.select_tasks("matrix")
        self.assertEqual(grouped, matrix.TASKS)
        for name, group in INDIVIDUAL_TASKS.items():
            if group == "verify:cli-matrix":
                (alone,) = matrix.select_tasks(name)
                self.assertIn(alone, grouped, name)

        windows_lines = tasks["verify:windows"]["run"].splitlines()
        self.assertIn("python -B tests/window_verification/run.py windows", windows_lines)
        durable_lines = tasks["verify:durable-window"]["run"].strip().splitlines()
        self.assertEqual(durable_lines, ["python -B tests/window_verification/run.py durable"])
        windows = window_plan()
        durable = windows.plan("durable")
        self.assertTrue(durable)
        self.assertEqual(windows.plan("windows")[: len(durable)], durable)

    def test_only_the_exact_recipe_is_delegated(self):
        out = Path("/private/masters/production-speed")
        opted = {artifact.STATE_VARIABLE: "/private/session"}
        plain = expected_flags(*REUSED) + [f"-out:{out}"]
        with mock.patch.dict(os.environ, opted):
            self.assertEqual(matrix.build_command(*REUSED, out, opted), [*HELPER, *plain])
            for variant, mode in (("production", "none"), ("driver", "none"), ("driver", "speed")):
                self.assertEqual(
                    matrix.build_command(variant, mode, out, opted),
                    matrix.command(variant, mode, out),
                    (variant, mode),
                )
            for env in ({}, {artifact.STATE_VARIABLE: ""}):
                self.assertEqual(matrix.build_command(*REUSED, out, env), plain, env)
            for changed in (
                [item.replace("cmd/noko", "cmd/other") for item in plain],
                [item for item in plain if item != "-vet"],
                [*plain[:-1], "-debug", plain[-1]],
                [*plain[:-1], "-define:RUNHOST_DRIVER=true", plain[-1]],
                [item.replace("-o:speed", "-o:none") for item in plain],
            ):
                with mock.patch.object(matrix, "command", return_value=changed):
                    self.assertEqual(matrix.build_command(*REUSED, out, opted), changed)
            # The variant and mode refuse on their own, even beside the exact plain recipe.
            with mock.patch.object(matrix, "command", return_value=plain):
                for other in (("driver", "speed"), ("production", "none")):
                    self.assertEqual(matrix.build_command(*other, out, opted), plain, other)

    def test_selection(self):
        self.assertEqual(len(set(NAMES)), len(NAMES))
        self.assertEqual(matrix.select_tasks("matrix"), matrix.TASKS)
        for task in matrix.TASKS:
            self.assertEqual(matrix.select_tasks(task[0]), (task,))
        for unknown in ("", "verify", "test:model-switch "):
            with self.assertRaises(SystemExit):
                matrix.select_tasks(unknown)

    def test_scripts_copy_the_planned_destinations(self):
        for name, script, sequence in matrix.TASKS:
            text = (HERE / script).read_text()
            self.assertTrue(text.startswith("set -eu\n"), name)
            self.assertEqual(copied(text), list(sequence), name)
            legacy = [LEGACY] if name == "verify:durable-plan" else []
            self.assertEqual(root_builds(text), legacy, name)

    def test_legacy_source_is_pinned(self):
        lines = [line.strip() for line in (HERE / "durable_plan.sh").read_text().splitlines()]
        for wanted in (
            "pre_change=e2d16fb06f3cf04b08085436fd4f5672f406fa23",
            'git archive --format=tar -o "$legacy_src.tar" "$pre_change" odin examples',
            'tar -x -f "$legacy_src.tar" -C "$legacy_src"',
            LEGACY,
        ):
            self.assertEqual(lines.count(wanted), 1, wanted)

    def test_changed_copy_plans_are_detected(self):
        _, script, sequence = matrix.TASKS[0]
        text = (HERE / script).read_text()
        first = copy_lines(text)[0]
        for old, new in (
            ("$1/production-", "$1/driver-"),
            ("production-$mode", "production-speed"),
            ('"$1/production-', '"$work/production-'),
            ('"$work/noko-$mode"', '"$work/noko-other-$mode"'),
            (first, ""),
            (first, first + "\n" + first),
        ):
            changed = text.replace(old, new, 1)
            self.assertNotEqual(changed, text, old)
            self.assertNotEqual(copied(changed), list(sequence), new)
        legacy = (HERE / "durable_plan.sh").read_text()
        for old, new in (
            ('cd "$legacy_src" && ', ""),
            (" -vet", ""),
            ('-o:"$mode"', "-o:speed"),
            ("odin/cmd/noko ", "odin/cmd/other "),
            ("noko-legacy-", "noko-"),
        ):
            changed = legacy.replace(LEGACY, LEGACY.replace(old, new))
            self.assertNotEqual(changed, legacy, old)
            self.assertNotEqual(root_builds(changed), [LEGACY], old)

    def test_main_accepts_planned_selections(self):
        """Positive control for the refusals below."""
        with tempfile.TemporaryDirectory(prefix="cli check ") as other:
            for name in ("matrix", *NAMES):
                with (
                    mock.patch.dict(os.environ, {"RAVEN_RUN_DIR": other}),
                    mock.patch.object(matrix, "execute", return_value=5) as execute,
                    contextlib.chdir(ROOT),
                ):
                    self.assertEqual(matrix.main([name]), 5, name)
                    execute.assert_called_once_with(matrix.select_tasks(name), ROOT, other)

    def test_main_refuses_bad_invocations(self):
        with tempfile.TemporaryDirectory(prefix="cli check ") as other:
            for argv, run_dir, cwd in (
                ([], other, ROOT),
                (["matrix", "matrix"], other, ROOT),
                (["unknown"], other, ROOT),
                (["matrix"], "", ROOT),
                (["matrix"], ".", ROOT),
                (["matrix"], os.path.join(other, "absent"), ROOT),
                (["matrix"], other, other),
            ):
                with (
                    mock.patch.dict(os.environ, {"RAVEN_RUN_DIR": run_dir}),
                    mock.patch.object(matrix, "execute") as execute,
                    contextlib.chdir(cwd),
                ):
                    with self.assertRaises(SystemExit, msg=(argv, run_dir, cwd)):
                        matrix.main(argv)
                    execute.assert_not_called()


class Behavior(unittest.TestCase):
    def setUp(self):
        # The gate may itself run inside a session. Each test opts in explicitly.
        environment = mock.patch.dict(os.environ)
        environment.start()
        self.addCleanup(environment.stop)
        for variable in SESSION_VARIABLES:
            os.environ.pop(variable, None)
        temporary = tempfile.TemporaryDirectory(prefix="cli check ")
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name).resolve()
        self.root = base / "check out"
        self.scripts = self.root / "tests/cli_verification"
        self.scripts.mkdir(parents=True)
        # As in a checkout, .raven is a link and the invocation's run lives inside it.
        self.raven = base / "raven store"
        self.raven.mkdir()
        (self.root / ".raven").symlink_to(self.raven)
        self.run_dir = self.raven / "outer run"
        self.run_dir.mkdir(mode=0o700)
        # Stands in for the directories that Raven creates and removes per launch.
        self.works = base / "launch work"
        self.works.mkdir()
        self.launches = []
        self.stamp = "first"
        self.built = []
        self.products = []
        self.build_envs = []
        self.reports = []

    def fake_build(self, argv, cwd, env):
        self.assertEqual(cwd, self.root)
        self.assertTrue(argv[-1].startswith("-out:"))
        self.built.append(argv[:-1])
        self.build_envs.append(env)
        product = Path(argv[-1].removeprefix("-out:"))
        self.products.append(product)
        product.write_text(" ".join(argv[:-1]) + "\n" + self.stamp + "\n")
        product.chmod(0o755)
        return 0

    def raven_argv(self, script, masters):
        raven = str(self.root / ".raven/raven")
        return [raven, "builds", "run", "--", "sh", "-e", str(script), str(masters)]

    def fake_raven(self, argv, cwd, env, stdout, stderr):
        """Run the wrapped shell with a fresh opaque directory. Remove it on success only."""
        self.assertEqual(argv, self.raven_argv(argv[-2], argv[-1]))
        self.assertEqual(cwd, self.root)
        self.assertEqual(env["PWD"], str(self.root))
        self.assertNotIn("RAVEN_RUN_DIR", env)
        work = Path(tempfile.mkdtemp(dir=self.works))
        launch = {"argv": argv, "env": env, "output": (stdout, stderr), "work": work}
        launch["built"] = len(self.built)
        # Permissions as the script finds them, before any cleanup restores write access.
        masters = Path(argv[-1])
        launch["sealed"] = {
            path.name: stat.S_IMODE(path.lstat().st_mode)
            for path in (masters, *masters.iterdir())
        }
        self.launches.append(launch)
        done = subprocess.run(
            argv[4:],
            cwd=cwd,
            env=dict(env, RAVEN_RUN_DIR=str(work)),
            stdout=stdout,
            stderr=stderr,
        )
        if done.returncode == 0:
            # Inspect the deliveries before the directory goes away.
            launch["files"] = {
                path.relative_to(work).as_posix(): (
                    path.read_text(),
                    path.lstat().st_mode,
                    path.lstat().st_nlink,
                )
                for path in work.rglob("*")
                if not path.is_dir()
            }
            shutil.rmtree(work)
        return done

    def execute(self, tasks, builder=None, launcher=None):
        return matrix.execute(
            tasks,
            self.root,
            self.run_dir,
            builder=builder or self.fake_build,
            report=self.reports.append,
            output=subprocess.DEVNULL,
            launcher=launcher or self.fake_raven,
        )

    def script(self, name, body):
        (self.scripts / name).write_text('set -eu\nwork="$RAVEN_RUN_DIR"\nmode=none\n' + body)

    def one(self, variant="production"):
        return (("one", "one.sh", (("none", variant, "a"),)),)

    def real_copy_scripts(self):
        """Run only the real cp lines of each script, without its other checks."""
        for _, script, _ in matrix.TASKS:
            lines = copy_lines((HERE / script).read_text())
            (self.scripts / script).write_text(
                'set -eu\nwork="$RAVEN_RUN_DIR"\nmkdir "$work/none" "$work/speed"\n'
                "for mode in none speed; do\n" + "\n".join(lines) + "\ndone\n"
            )

    def assert_deliveries(self, tasks, masters):
        self.assertEqual(len(self.launches), len(tasks))
        for launch, (name, script, sequence) in zip(self.launches, tasks):
            self.assertEqual(
                launch["argv"], self.raven_argv(self.scripts / script, masters), name
            )
            self.assertEqual(launch["built"], len(pairs(tasks)), name)
            sealed = {f"{variant}-{mode}": 0o555 for variant, mode in pairs(tasks)}
            self.assertEqual(launch["sealed"], {masters.name: 0o500, **sealed}, name)
            self.assertEqual(launch["output"], (subprocess.DEVNULL, subprocess.DEVNULL), name)
            got = launch["files"]
            self.assertEqual(set(got), {out for _, _, out in sequence}, name)
            for mode, variant, out in sequence:
                flags = " ".join(expected_flags(variant, mode))
                content, permissions, links = got[out]
                self.assertEqual(content, f"{flags}\n{self.stamp}\n", name)
                self.assertTrue(stat.S_ISREG(permissions), name)
                self.assertTrue(permissions & stat.S_IXUSR, name)
                self.assertEqual(links, 1, name)

    def assert_builds(self, tasks):
        wanted = [expected_flags(variant, mode) for variant, mode in pairs(tasks)]
        self.assertEqual(self.built, wanted)

    def run_fresh(self, tasks, builder=None):
        before = set(self.run_dir.glob("cm.*"))
        self.built.clear()
        self.products.clear()
        self.launches.clear()
        self.assertEqual(self.execute(tasks, builder), 0, self.reports)
        (created,) = set(self.run_dir.glob("cm.*")) - before
        self.assert_builds(tasks)
        self.assert_deliveries(tasks, created / "m")
        self.assertEqual(list(self.raven.iterdir()), [self.run_dir])
        self.assertEqual(list(self.works.iterdir()), [])
        self.assertEqual(
            self.products,
            [created / "m" / f"{variant}-{mode}" for variant, mode in pairs(tasks)],
        )
        for product in self.products:
            self.assertEqual(product.stat().st_mode & 0o777, 0o555)
        self.assertEqual((created / "m").stat().st_mode & 0o777, 0o700)
        return created

    def test_group_and_standalone_deliveries(self):
        self.real_copy_scripts()
        self.run_fresh(matrix.TASKS)
        grouped = len(self.built)
        self.assertEqual(grouped, len(pairs(matrix.TASKS)))
        # Products of the grouped run stay in place and must never be picked up.
        self.stamp = "second"
        standalone = 0
        for task in matrix.TASKS:
            self.run_fresh((task,))
            standalone += len(self.built)
        self.assertEqual(standalone, sum(len(pairs((task,))) for task in matrix.TASKS))
        self.assertLess(grouped, standalone)

    def test_opted_in_runs_delegate_only_production_speed(self):
        self.real_copy_scripts()
        routed = []

        def builder(argv, cwd, env):
            delegated = argv[: len(HELPER)] == HELPER
            routed.append(delegated)
            return self.fake_build(argv[len(HELPER) :] if delegated else argv, cwd, env)

        session = {variable: f"opted {variable}" for variable in SESSION_VARIABLES}
        session[artifact.TASK_VARIABLE] = "verify:cli-matrix"
        selections = (matrix.TASKS, matrix.select_tasks("verify:durable-routes"))
        for opted in (True, False):
            for tasks in selections:
                with self.subTest(opted=opted, tasks=len(tasks)):
                    routed.clear()
                    self.build_envs.clear()
                    added = dict(session if opted else {}, RAVEN_RUN_DIR=str(self.run_dir))
                    with mock.patch.dict(os.environ, added):
                        self.run_fresh(tasks, builder)
                    self.assertEqual(routed, [opted and pair == REUSED for pair in pairs(tasks)])
                    launched = [launch["env"] for launch in self.launches]
                    for env in (*self.build_envs, *launched):
                        self.assertNotIn("RAVEN_RUN_DIR", env)
                        for variable in SESSION_VARIABLES:
                            self.assertEqual(env.get(variable), session[variable] if opted else None)
                        if opted:
                            self.assertEqual(env[artifact.TASK_VARIABLE], "verify:cli-matrix")
                    temps = {env["TMPDIR"] for env in launched}
                    temps.add(self.build_envs[0]["TMPDIR"])
                    self.assertEqual(len(temps), len(tasks) + 1)

    def session_fixture(self):
        """A fixture checkout source and a fake compiler for real artifact sessions."""
        source = self.root / artifact.SOURCE
        source.mkdir(parents=True)
        self.main_source = source / "main.odin"
        self.main_source.write_text("package main\n")
        self.tools = self.root.parent / "tools"
        self.tools.mkdir()
        compiler = self.tools / "odin"
        compiler.write_text(FAKE_COMPILER.format(python=sys.executable))
        compiler.chmod(0o700)
        (self.tools / "stamp").write_text(self.stamp)
        self.sessions = self.root.parent / artifact.session_parent_name(self.root)
        self.sessions.mkdir()
        self.helper_errors = []
        os.environ["PATH"] = f"{self.tools}{os.pathsep}{os.environ['PATH']}"

    @contextlib.contextmanager
    def session(self):
        config = artifact.Config(root=self.root)
        with artifact.session(config, self.sessions) as (state, environment, errors):
            with mock.patch.dict(os.environ, environment):
                yield state
        self.assertEqual(errors, [])
        self.assertFalse(state.exists())
        self.assertEqual(list(self.raven.iterdir()), [self.run_dir])

    def session_build(self, argv, cwd, env):
        """Direct builds are faked. Delegated builds run the real session helper."""
        if argv[: len(HELPER)] != HELPER:
            return self.fake_build(argv, cwd, env)
        helper = [sys.executable, "-IB", "-c", SESSION_HELPER, str(ROOT / "scripts")]
        done = subprocess.run(
            [*helper, str(self.root), str(self.tools), *argv[len(HELPER) :]],
            cwd=cwd,
            env=env,
            capture_output=True,
            text=True,
        )
        self.helper_errors.append(done.stderr)
        return done.returncode

    def compiler_calls(self):
        log = self.tools / "calls"
        return log.read_text().split() if log.exists() else []

    def sealed_directory(self, state):
        return Path(json.loads((state / artifact.PUBLISHED).read_text())["directory"])

    def test_session_reuses_one_production_speed_build(self):
        self.real_copy_scripts()
        self.session_fixture()
        speed = " ".join(expected_flags(*REUSED)) + "\nfirst\n"
        with self.session() as state:
            for stamp, calls in (("first", ["build"]), ("second", ["build", "check"])):
                self.stamp = stamp
                (self.tools / "stamp").write_text(stamp)
                self.launches.clear()
                self.assertEqual(self.execute(matrix.TASKS, self.session_build), 0, self.reports)
                self.assertEqual(self.compiler_calls(), calls)
                for launch, (name, _, sequence) in zip(self.launches, matrix.TASKS, strict=True):
                    for mode, variant, out in sequence:
                        content, permissions, links = launch["files"][out]
                        wanted = " ".join(expected_flags(variant, mode)) + f"\n{stamp}\n"
                        self.assertEqual(
                            content, speed if (variant, mode) == REUSED else wanted, name
                        )
                        self.assertTrue(permissions & stat.S_IXUSR, name)
                        self.assertEqual(links, 1, name)
                master = self.sealed_directory(state) / artifact.MASTER
                self.assertEqual(master.read_text(), speed)
                self.assertEqual(master.stat().st_mode & 0o777, artifact.MASTER_MODE)
            found = [entry["event"] for entry in artifact.events(state)]
            self.assertEqual(found, ["build", "check", "copy"])

    def speed_only(self):
        return (("one", "one.sh", (("speed", "production", "a"),)),)

    def assert_speed_build_refused(self, status):
        """No script starts and the private masters stay empty and removable."""
        self.script("one.sh", 'touch "$PWD/later"\n')
        before = set(self.run_dir.glob("cm.*"))
        self.reports.clear()
        self.launches.clear()
        self.assertEqual(self.execute(self.speed_only(), self.session_build), status, self.reports)
        self.assertEqual(self.reports[-1], f"cli-matrix: failure build status={status}")
        self.assertEqual(self.launches, [])
        self.assertFalse((self.root / "later").exists())
        (created,) = set(self.run_dir.glob("cm.*")) - before
        self.assertEqual(list((created / "m").iterdir()), [])
        self.assertEqual((created / "m").stat().st_mode & 0o777, 0o700)

    def test_session_rejections_launch_nothing(self):
        self.session_fixture()

        def forged(state):
            os.environ[artifact.CAPABILITY_VARIABLE] = "0" * 64

        def tampered(state):
            directory = self.sealed_directory(state)
            directory.chmod(0o700)
            master = directory / artifact.MASTER
            master.chmod(0o700)
            master.write_text("tampered")
            master.chmod(artifact.MASTER_MODE)
            directory.chmod(artifact.SEALED_MODE)

        def drifted(state):
            self.main_source.write_text("package drifted\n")

        for damage in (forged, tampered, drifted):
            with self.subTest(damage=damage.__name__), self.session() as state:
                self.script("one.sh", "")
                self.assertEqual(self.execute(self.speed_only(), self.session_build), 0)
                damage(state)
                self.helper_errors.clear()
                self.assert_speed_build_refused(artifact.REJECTED)
                self.assertIn("noko-artifact: rejected:", "".join(self.helper_errors))

    def test_session_fallback_runs_the_original_build(self):
        self.session_fixture()
        (self.tools / "unproven").touch()
        self.script("one.sh", "")
        with self.session() as state:
            for _ in range(2):
                self.assertEqual(self.execute(self.speed_only(), self.session_build), 0)
            self.assertEqual(self.compiler_calls(), ["build", "build"])
            found = [(entry["event"], entry["reason"]) for entry in artifact.events(state)]
            self.assertEqual(found, [("fallback", "unproven-toolchain")] * 2)
            (self.tools / "fail").touch()
            self.assert_speed_build_refused(7)

    def test_session_keeps_compiler_statuses(self):
        self.session_fixture()
        for flag, status in (("fail", 7), ("signal", 128 + signal.SIGTERM)):
            for fallback in (False, True):
                with self.subTest(flag=flag, fallback=fallback):
                    (self.tools / flag).touch()
                    if fallback:
                        (self.tools / "unproven").touch()
                    with self.session():
                        self.assert_speed_build_refused(status)
                    (self.tools / flag).unlink()
                    (self.tools / "unproven").unlink(missing_ok=True)
        # The helper starts, so a compiler it cannot launch is a build status.
        (self.tools / "unproven").touch()
        denied = self.root.parent / "denied"
        denied.mkdir()
        (denied / "odin").write_text("")
        for path, status in ((self.root.parent / "absent", 127), (denied, 126)):
            with self.subTest(status=status):
                with mock.patch.dict(os.environ, {"PATH": str(path)}), self.session():
                    self.assert_speed_build_refused(status)

    def test_changed_builds_are_detected(self):
        self.real_copy_scripts()
        self.run_fresh(matrix.TASKS)
        good = list(self.built)
        first, second = good[0], good[1]
        for changed in (
            good[1:],
            good + [first],
            good[::-1],
            [[item for item in first if item != "-vet"], *good[1:]],
            [[item.replace("-o:none", "-o:speed") for item in first], *good[1:]],
            [[item.replace("cmd/noko", "cmd/other") for item in first], *good[1:]],
            [first, [item for item in second if not item.startswith("-define:")], *good[2:]],
        ):
            self.built = changed
            with self.assertRaises(AssertionError, msg=changed):
                self.assert_builds(matrix.TASKS)

    def test_builds_precede_serial_scripts(self):
        def builder(argv, cwd, env):
            with (self.root / "order").open("a") as order:
                order.write("build\n")
            return self.fake_build(argv, cwd, env)

        for name in ("one", "two"):
            self.script(
                f"{name}.sh",
                f'echo "start {name}" >> "$PWD/order"\nsleep 0.2\n'
                f'echo "end {name}" >> "$PWD/order"\n',
            )
        tasks = (
            ("one", "one.sh", (("none", "production", "a"),)),
            ("two", "two.sh", (("none", "driver", "b"),)),
        )
        self.assertEqual(self.execute(tasks, builder), 0, self.reports)
        self.assertEqual(
            (self.root / "order").read_text().splitlines(),
            ["build", "build", "start one", "end one", "start two", "end two"],
        )
        labels = ("build production -o:none", "build driver -o:none", "task one", "task two")
        self.assertEqual(len(self.reports), len(labels), self.reports)
        for line, label in zip(self.reports, labels):
            self.assertRegex(line, rf"\Acli-matrix: {label} status=0 seconds=\d+\.\d\Z")

    def test_scratch_is_disjoint(self):
        body = (
            'printf "%s\\n" "$(pwd -P)" "$RAVEN_RUN_DIR" "$TMPDIR" "$TMP" "$TEMP" '
            '>> "$PWD/seen"\n'
        )
        self.script("one.sh", body)
        self.script("two.sh", body)
        sequence = (("none", "production", "a"), ("none", "driver", "b"))
        tasks = (("one", "one.sh", sequence), ("two", "two.sh", sequence))
        with mock.patch.dict(os.environ, {"RAVEN_RUN_DIR": str(self.run_dir)}):
            self.assertEqual(self.execute(tasks), 0, self.reports)
        seen = (self.root / "seen").read_text().splitlines()
        first, second = seen[:5], seen[5:]
        for (cwd, work, *temps), launch in zip((first, second), self.launches):
            self.assertEqual(cwd, str(self.root))
            self.assertEqual(work, str(launch["work"]))
            self.assertEqual(temps, [launch["env"]["TMPDIR"]] * 3)
        build_temps = set()
        for env in self.build_envs:
            self.assertNotIn("RAVEN_RUN_DIR", env)
            self.assertEqual(len({env["TMPDIR"], env["TMP"], env["TEMP"]}), 1)
            build_temps.add(env["TMPDIR"])
        (build_temp,) = build_temps
        masters = self.launches[0]["argv"][-1]
        private = [build_temp, masters, first[1], first[2], second[1], second[2]]
        self.assertEqual(len(set(private)), 6)
        for item in (build_temp, masters, first[2], second[2]):
            self.assertEqual(Path(item).parent.parent, self.run_dir)

    def test_runner_leaves_task_directories_to_raven(self):
        """The launcher gets no run directory, and the runner makes and moves none."""
        self.script("one.sh", 'touch "$work/evidence"\n')
        with mock.patch.dict(os.environ, {"RAVEN_RUN_DIR": str(self.run_dir)}):
            self.assertEqual(self.execute(self.one()), 0, self.reports)
        (launch,) = self.launches
        self.assertEqual(set(launch["files"]), {"evidence"})
        self.assertEqual(list(self.raven.iterdir()), [self.run_dir])
        (base,) = self.run_dir.iterdir()
        self.assertEqual({item.name for item in base.iterdir()}, {"m", "tb", "t1"})

    def test_failed_scratch_stays_in_place(self):
        self.script(
            "one.sh",
            'printf "%s" "$work" > "$PWD/where"\ntouch "$work/evidence"\nexit 3\n',
        )
        self.assertEqual(self.execute(self.one()), 3, self.reports)
        work = Path((self.root / "where").read_text())
        self.assertEqual(work, self.launches[0]["work"])
        self.assertEqual([item.name for item in work.iterdir()], ["evidence"])

    def test_copies_and_masters_are_independent(self):
        copy = 'cp "$1/production-$mode" "$work/{}"\n'
        self.script(
            "one.sh",
            'test ! -w "$1"\ntest ! -w "$1/production-none"\n'
            + copy.format("a")
            + copy.format("b")
            + 'chmod u+w "$work/a"\nprintf x >> "$work/a"\n'
            + 'if cmp -s "$work/a" "$work/b"; then exit 1; fi\n'
            + copy.format("c")
            + 'cmp "$work/b" "$work/c"\n',
        )
        self.assertEqual(self.execute(self.one()), 0, self.reports)

    def rejected(self, body="", label=None, builder=None, launcher=None):
        """label is None when the script itself fails rather than the runner."""
        self.reports.clear()
        self.script("one.sh", body + 'touch "$PWD/later"\n')
        self.script("after.sh", 'touch "$PWD/after"\n')
        status = self.execute((*self.one(), ("after", "after.sh", ())), builder, launcher)
        self.assertNotEqual(status, 0, body)
        failures = [item for item in self.reports if item.startswith("cli-matrix: failure ")]
        wanted = [] if label is None else [f"cli-matrix: failure {label} status={status}"]
        self.assertEqual(failures, wanted, body)
        self.assertFalse((self.root / "later").exists(), body)
        self.assertFalse((self.root / "after").exists(), body)
        self.assertNotIn(str(self.root.parent), "\n".join(self.reports))
        for masters in self.run_dir.glob("cm.*/m"):
            self.assertEqual(masters.stat().st_mode & 0o777, 0o700)
        return status

    def test_build_failures(self):
        self.assertEqual(self.rejected(label="build", builder=lambda *_: 7), 7)
        self.assertEqual(self.rejected(label="build", builder=lambda *_: -9), 137)

        def absent(*_):
            raise FileNotFoundError("odin")

        self.assertEqual(self.rejected(label="build-launch", builder=absent), 127)
        self.assertRegex(
            "\n".join(self.reports),
            r"cli-matrix: build production -o:none status=127 seconds=\d+\.\d",
        )

    def test_existing_master_target_is_refused(self):
        """A product that appears before its own build is never accepted."""

        def plants_next(argv, cwd, env):
            self.fake_build(argv, cwd, env)
            product = Path(argv[-1].removeprefix("-out:"))
            shutil.copy(product, product.with_name("driver-none"))
            return 0

        self.assertEqual(self.execute(matrix.TASKS, plants_next), 1)
        self.assertEqual(len(self.built), 1)
        self.assertEqual(self.reports[-1], "cli-matrix: failure foreign-product status=1")
        self.assertFalse([line for line in self.reports if line.startswith("cli-matrix: task ")])

    def test_later_build_failure_stops_the_run(self):
        calls = []

        def second_fails(argv, cwd, env):
            calls.append(argv)
            return 7 if len(calls) == 2 else self.fake_build(argv, cwd, env)

        self.assertEqual(self.execute(matrix.TASKS, second_fails), 7)
        self.assertEqual(len(calls), 2)
        self.assertEqual(self.reports[-1], "cli-matrix: failure build status=7")
        self.assertFalse([line for line in self.reports if line.startswith("cli-matrix: task ")])

    def assert_launch_failure(self):
        """The diagnostic, then the timing of the task that failed, and no later task."""
        failed, timing = self.reports[-2:]
        self.assertEqual(failed, "cli-matrix: failure task-launch status=127")
        self.assertRegex(timing, r"\Acli-matrix: task one status=127 seconds=\d+\.\d\Z")
        tasks = [line for line in self.reports if line.startswith("cli-matrix: task ")]
        self.assertEqual(tasks, [timing])

    def test_launch_failures_and_forwarded_statuses(self):
        with mock.patch.dict(os.environ, {"PATH": str(self.run_dir / "absent")}):
            self.assertEqual(self.rejected(label="task-launch"), 127)
        self.assert_launch_failure()

        # A distinct Raven status and a signal both keep their first status.
        # These launchers run no script, so count the launches to show the stop.
        for code, status in ((73, 73), (-signal.SIGTERM, 128 + signal.SIGTERM)):
            launcher = mock.Mock(return_value=subprocess.CompletedProcess([], code))
            self.assertEqual(self.rejected(launcher=launcher), status)
            launcher.assert_called_once()
        # The default launcher runs Raven by path. This fixture has none. Run in a
        # separate process with the default report to see what a caller sees.
        program = (
            "import sys\n"
            "from pathlib import Path\n"
            "sys.path.insert(0, sys.argv[1])\n"
            "import matrix\n"
            "def build(argv, cwd, env):\n"
            "    product = Path(argv[-1].removeprefix('-out:'))\n"
            "    product.write_text('x')\n"
            "    product.chmod(0o755)\n"
            "    return 0\n"
            "tasks = (('one', 'one.sh', (('none', 'production', 'a'),)),\n"
            "         ('after', 'after.sh', ()))\n"
            "sys.exit(matrix.execute(tasks, sys.argv[2], sys.argv[3], builder=build))\n"
        )
        done = subprocess.run(
            [sys.executable, "-B", "-c", program, str(HERE), str(self.root), str(self.run_dir)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(done.returncode, 127, done.stdout + done.stderr)
        self.assertEqual(done.stderr, "")
        self.assertNotIn(str(self.root.parent), done.stdout)
        self.reports = done.stdout.splitlines()
        self.assertEqual(len(self.reports), 3, self.reports)
        self.assert_launch_failure()
        self.assertFalse((self.root / "later").exists())
        self.assertFalse((self.root / "after").exists())

    def test_other_launch_errors_report_126(self):
        denied = mock.Mock(side_effect=PermissionError("denied"))
        self.assertEqual(self.rejected(label="build-launch", builder=denied), 126)
        denied.assert_called_once()
        denied.reset_mock()
        self.assertEqual(self.rejected(label="task-launch", launcher=denied), 126)
        denied.assert_called_once()
        self.assertRegex(self.reports[-1], r"\Acli-matrix: task one status=126 seconds=\d+\.\d\Z")

    def test_interruption_releases_masters_and_stops(self):
        """The exception survives, masters are writable again and nothing later starts."""
        self.script("one.sh", "")
        self.script("after.sh", "")
        tasks = (*self.one(), ("after", "after.sh", ()))
        for builder, launcher, last in (
            (mock.Mock(side_effect=KeyboardInterrupt), None, "build production -o:none"),
            (None, mock.Mock(side_effect=KeyboardInterrupt), "task one"),
        ):
            with self.subTest(last=last):
                self.reports.clear()
                with self.assertRaises(KeyboardInterrupt):
                    self.execute(tasks, builder, launcher)
                (builder or launcher).assert_called_once()
                self.assertRegex(self.reports[-1], rf"\Acli-matrix: {last} status=1 seconds=")
                for masters in self.run_dir.glob("cm.*/m"):
                    self.assertEqual(masters.stat().st_mode & 0o777, 0o700)

    def test_unusable_products(self):
        def writer(content, mode):
            def build(argv, cwd, env):
                product = Path(argv[-1].removeprefix("-out:"))
                product.write_text(content)
                product.chmod(mode)
                return 0

            return build

        def linked(symbolic):
            def build(argv, cwd, env):
                product = Path(argv[-1].removeprefix("-out:"))
                other = self.root / f"other {symbolic}"
                other.write_text("x")
                other.chmod(0o755)
                if symbolic:
                    product.symlink_to(other)
                else:
                    product.hardlink_to(other)
                return 0

            return build

        for builder in (
            lambda *_: 0,
            writer("", 0o755),
            writer("x", 0o644),
            linked(True),
            linked(False),
        ):
            self.rejected(label="product", builder=builder)

    def test_script_failures(self):
        self.assertEqual(self.rejected("exit 9\n"), 9)
        self.assertRegex("\n".join(self.reports), r"cli-matrix: task one status=9 seconds=")
        self.rejected("false\n")
        self.rejected('cp "$1/driver-$mode" "$work/a"\n')
        self.rejected('cp "$1/production-$mode" "$work/absent/a"\n')
        # A failing script keeps its own status even when it also damaged a master.
        self.assertEqual(self.rejected('chmod 700 "$1/production-none"\nexit 9\n'), 9)

    def test_damaged_masters(self):
        master = '"$1/production-none"'
        for damage in (
            f"chmod u+w {master}\nprintf x >> {master}\n",
            f'chmod u+w "$1"\ncp {master} "$work/swap"\nmv -f "$work/swap" {master}\n',
            f"chmod 700 {master}\n",
            f'ln {master} "$work/hard"\n',
            'chmod u+w "$1"\ntouch "$1/extra"\n',
            f'chmod u+w "$1"\nrm -f {master}\n',
        ):
            self.reports.clear()
            self.script("one.sh", damage)
            self.script("after.sh", 'touch "$PWD/after"\n')
            status = self.execute((*self.one(), ("after", "after.sh", ())))
            self.assertEqual(status, 1, damage)
            self.assertIn("cli-matrix: failure master-changed status=1", self.reports, damage)
            self.assertFalse((self.root / "after").exists(), damage)

    def test_unreadable_snapshots_are_rejected(self):
        """Two failed reads compare equal and must not count as unchanged masters."""
        self.script("one.sh", "")
        self.script("after.sh", 'touch "$PWD/after"\n')
        with mock.patch.object(matrix, "snapshot", return_value=None):
            status = self.execute((*self.one(), ("after", "after.sh", ())))
        self.assertNotEqual(status, 0, self.reports)
        self.assertFalse((self.root / "after").exists())

    def test_cleanup_errors_are_reported(self):
        """A cleanup error fails a clean run and never replaces an earlier status."""
        real_chmod = Path.chmod

        def denied(path, mode, **options):
            if path.name == "m" and mode == 0o700:
                raise PermissionError("denied")
            return real_chmod(path, mode, **options)

        for body, wanted in (("", None), ("exit 9\n", 9)):
            with self.subTest(body=body):
                self.reports.clear()
                self.script("one.sh", body)
                with mock.patch.object(Path, "chmod", denied):
                    status = self.execute(self.one())
                if wanted is None:
                    self.assertNotEqual(status, 0, self.reports)
                else:
                    self.assertEqual(status, wanted, self.reports)
                self.assertEqual(
                    self.reports[-1], "cli-matrix: failure cleanup status=1", self.reports
                )
                self.assertNotIn(str(self.root.parent), "\n".join(self.reports))


if __name__ == "__main__":
    unittest.main()
